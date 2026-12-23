# Decision: WAL dispatch crash semantics

**Status:** accepted 2026-04-09; brought up to date with the worker
change on 2026-12-17 (four kinds of entry resolve a dispatch, and a
start ends an unresolved dispatch instead of running its worker
again); facts corrected and decision reconfirmed
by the owner on 2026-12-04; a marker for worker transactions and a
start that checks the log against it adopted on 2026-12-05 (the section
"Decision: a marker for worker transactions" below, which changes what
a crash can do). The earlier version said SQLite is fsynced and
that the WAL is written after the commit. Both were wrong. Exactly once
through a machine failure adopted on 2026-12-23 (owner's choice "Full",
worker gaps PR E): the worker's entries and SQLite's journal are
synced where the section "Decision: exactly once through a machine
failure" says, and a start keeps the runs' ends it used to set aside.
It replaces "Decision: accept the gap" for workers; the sections before
it say what the server did until then.

## Context

Worker dispatches are recorded in the WAL, in the same entry as the
handler's SQL writes. The WAL is the only record of an unfinished
dispatch: the pending index is rebuilt from it at startup.

Neither file is synced per commit (until 2026-12-23; since, a
worker's entries and transactions are: "Decision: exactly once through
a machine failure" below):

- The WAL has no fsync. The kernel writes it back on its own schedule
  (up to about 30 s).
- SQLite runs with `journal_mode=WAL` and `synchronous=NORMAL`
  (`src/framework/storage.zig`), so it syncs at its checkpoints, not at each
  commit. This was measured at +21% throughput over `FULL`
  (`load-findings.md`).

The commit order is BEGIN → SQL → the marker, for an entry that
dispatches or completes a worker → WAL write → COMMIT → update the
in-memory pending index (`commit_execute_writes` in
`src/framework/server.zig`, `Wal.commit_prepared`).

## What a crash can do

**The process dies and the machine stays up** (panic, `kill -9`, OOM):

- No dispatch is lost. Once COMMIT returns, the WAL entry is already in
  the kernel's page cache and survives the process.
- A crash between the WAL write and COMMIT leaves a dispatch in the
  log for an order that rolled back. Before 2026-12-05 its worker ran
  at the next start, for a row that does not exist. Now the marker
  shows that the entry did not commit, and the start sets it aside:
  the worker does not run. An entry that resolves a dispatch, caught
  the same way, leaves the dispatch unresolved.
- Every dispatch unresolved at the restart (at most
  `in_flight_workers_max`) is ended `no_answer` at the start, and its
  failure operation runs. No worker runs again (`worker-operations.md`,
  decision 1; until 2026-12-17 each ran again).

**The machine dies** (power, kernel, VM host), as it was until
2026-12-23; since, a worker's entries and transactions are synced, and
none of the three below happens to one ("Decision: exactly once
through a machine failure"):

- The two files reach disk on separate schedules, so any combination is
  possible: the order without its dispatch, the dispatch without its
  order, or both lost after the client was told success.
- The dispatch without its order is set aside at the next start, as
  above: no worker runs for it then. If its worker had already run
  before the machine failed, what it did outside stays done.
- The order without its dispatch is reported at the next start
  (committed worker work the log does not hold) and cannot be rebuilt.
- A lost entry that resolved a dispatch, whose writes the database
  kept, means the dispatch is ended `no_answer` at the next start: its
  failure operation runs after the operation that resolved it had
  committed. (Until 2026-12-17: a finished worker ran again.)

## Decision: accept the gap

Superseded for workers on 2026-12-23 ("Decision: exactly once through a
machine failure"); it still holds for every other mutation.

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
loses nothing. Failure operations must already write only when the
row is still in the state the worker was dispatched for, because a
restart ends anything in flight as a failure.

## What the developer must do

- Make workers safe to run for a row that does not exist, and give the
  service each attempt's idempotency key, which a person's retry
  repeats (`docs/guide/workers.md`).
- Make the operations a worker names, and its failure operation,
  change nothing when the row is no longer in the state the worker was
  dispatched for (`WHERE payment_status = 'charging'`).
- Give stuck states a column that makes them findable, for example an
  order in `processing` with an old `updated_at`.

A cron (`docs/guide/cron.md`) can find such rows by their state and
time and act on them. The framework still has no way to tell a lost
dispatch from one still running: what the cron does with a row that is
old enough is the developer's decision.

## When the log cannot be written

A write to the log can fail (the disk is full, the device returns an
error). TigerBeetle stops there: a replica that cannot write its
journal is not a replica, and the cluster carries on without it. This
server is the only one, so it keeps running (owner, 2026-12-05) and
writes nothing more to the log until it is started again
(`Wal.disabled`).

Every entry still takes its place in the log's numbering, written or
not, because a dispatch is known by the place of its entry: before
2026-12-05 the numbering stopped with the writing, every later
dispatch had the identity of an earlier one, and whether a worker ran
depended on whether that earlier one had finished.

**No new dispatch while the log is off** (2026-12-11). A dispatch is
recorded only in its handle's log entry. Made while the log is off it
would be queued in memory and run, but if the server stopped before
it was resolved it would be gone with no record, though the
client had been told the request succeeded. So an operation whose
handle dispatches at least one worker is refused whole while the
server has no log, or its log is off (`dispatches_have_log` in
`server.zig`), before anything of it is applied:

- a request gets the failure page that says nothing changed and that
  asking again will not help (`failure_page.Outcome.failed`; it will
  not, until the server is restarted with a log it can write), with a
  warning that names the operation (`handle refused: no log`). Checked
  beside the check for room: when a sidecar's answer is parsed
  (`parse_combined_result_into_slot`), and after a Zig handle returns
  (`native_dispatches_refused`, whose transaction is rolled back);
- an operation a worker submitted (named or failure) is not sent at
  all while the log is off (below), so none of these is refused;
- a cron's run that dispatches ends as a refusal for room
  (`cron.Outcome.no_room`): the server, not the cron, lacks what the
  run needs, so it is not counted a failure and does not back off.

Reads, mutations that dispatch nothing, and crons that dispatch nothing
go on as before: their writes are in the database, which is the record
of them.

**Nothing worker-related commits without its entry** (2026-12-23,
`worker-gaps` part D). Before, the entry whose own write failed (and
turned the log off) committed with its dispatches, which then ran
unrecorded, and an end the log could not take was kept in memory and
acted on. Now:

1. A worker entry (one that dispatches, kind 1, kind 4) that cannot be
   written rolls its transaction back (`Wal.commit_prepared` answers
   `log_off`, as it answers `marker_refused` when the marker cannot
   move): a request gets the failure page, and a submitted operation is
   let go with the cause `no_log`, owed, not counted.
2. While the log is off no run is started and nothing is submitted
   (`Workers.log_off`). A run already out when the log fails ends, and
   its end (entry 5) is not written: it is in memory only, and
   `no_answer` after the restart. An entry 3 that cannot be written
   leaves its dispatch unresolved.

The cost is delay, never a second record: every unresolved dispatch
waits for the next start, which ends it once.

A server started with no log at all (test servers) is held to the same
rule as one whose log is off for dispatching requests. Before, a
dispatching mutation committed there and its worker silently never ran:
the server only queued dispatches when it had a log (`wal_op_before >
0`). Those conditions are now assertions.

What running without the log costs, until the next start:

| | With the log | Without it |
|---|---|---|
| A request whose handler dispatches a worker | succeeds | **refused**, nothing applied: the failure page, asking again will not help. The request whose own entry failed to write is refused too: its transaction rolls back |
| A dispatch runs and the operation it names commits | yes | **not until the restart**: no run starts, nothing is submitted |
| The failure operation runs when the named one did not commit | yes | **not until the restart**, as above |
| A dispatch that is unfinished when the server stops ends `no_answer` at the restart, and its failure operation runs | yes | yes: no dispatch is in memory only |
| A dispatch that was resolved is not ended again after a restart | yes | yes: nothing resolves a dispatch without its entry |
| A run's end is what it answered after a restart (entry 5) | yes | **no**, for a run that ended while the log was off: `no_answer` |
| The log holds every committed write | yes | **no**: everything from the failure on is missing |

The server says so when it happens (one warning with all of the above)
and at every metrics interval while it lasts, with counts: entries not
written, and dispatches that wait for the restart.

**The log says that it has a hole when a worker's entry is in it**
(since 2026-12-05). The marker moves with every worker transaction,
written or not, so after the restart it names a place the log does not
hold: the start reports committed worker work that is missing, and
numbering goes on after the marker, which leaves the hole in the file
as a jump that every later start finds and reports. The same holds for
a machine failure that takes the log's end. A hole of plain mutations
only is still silent: nothing was written while the log could not be.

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
   not committed drops a worker's result. A plain mutation and an
   entry outside any transaction need none, and stay as they are. The cost falls on the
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

## Decision: a marker for worker transactions, and a tail set aside at startup (2026-12-05)

Adopted (owner, 2026-12-05). Option 2 above, with the recovery step it
turned out to need. Built in `src/framework/wal.zig` and
`src/framework/storage.zig`.

### What it guarantees

Worker execution agrees with committed transactions:

1. A worker runs only for a dispatch whose transaction is in the
   database.
2. A dispatch counts as finished only when the transaction of the
   operation that resolved it is in the database (entry kinds 1 and
   4), or when it was resolved by an entry of no transaction: the run
   named none (3), or neither operation committed (2).
3. A committed worker transaction whose entry the log does not hold is
   reported at the next start, and at every start after it.
4. A start on a database and a log that are not one history is
   refused, and changes nothing.

It does not make the log complete, does not recover lost writes, and
replays nothing.

### What is stored

One row in a table of the framework's own, `tiger_web_log`, in the
project's database:

- **The lineage**: 128 random bits, written once when a database is
  first opened by a server, and synced to disk then. The log's root
  entry carries the same value in its body, and every later entry is
  chained from the root, so every entry belongs to that lineage. No
  write per transaction.
- **The marker**: the number and checksum of the last entry that
  dispatched a worker or resolved a dispatch in its transaction (kinds
  1 and 4) and whose transaction committed. It is written inside that
  transaction and no other. A plain mutation and an entry of kind 2, 3
  or 5 do not touch the database for it.

Nothing about what a worker is or was given is in SQLite. That stays
in the log.

### The order of a transaction

BEGIN → the handler's SQL → the marker (worker entries only) → the
entry is written to the log → COMMIT (`Wal.commit_prepared`).

The marker is written before the entry so that a marker SQLite refuses
(a full disk) fails the request like any other write, with nothing in
the log. After the entry is written only the COMMIT is left, and a
COMMIT that fails stops the process.

### What a start does, before the server accepts work

| What it finds | What it does |
|---|---|
| The log's lineage is the database's, and the entry at the marker's number has the marker's checksum | Starts |
| A worker entry after the marker (its transaction did not commit), and whatever follows it | Copies that tail to `<db>.wal.aside-...`, syncs the copy and its name, then cuts it from the log. Starts |
| An unreadable end (a torn write) | The same |
| The marker names an entry the log does not hold (the log is short, or was not there) | Starts, and says that committed worker work is missing. Numbering goes on after the marker, so the hole stays in the file as a jump |
| A jump in the numbering from an earlier hole | Starts, and says so again |
| Another lineage; or a log beside a database that has no row | Refuses |
| The entry at the marker's number has another checksum | Refuses: the two files went separate ways |
| The file is not a log; or the database's row is not what the server wrote | Refuses |
| The file is a log in a version's format this server does not read (it writes 4, and reads 3 and 4) | Refuses, and says both version numbers (`LogVersionUnsupported`) |
| A log of version 3 | Reads it as its own: kinds 0 to 2, where 1 and 2 resolve as in version 4. Entries appended to it are of version 4, and its root stays of 3 |
| A whole entry of a kind its version does not have | Refuses, and says the entry's op, kind and version (`EntryKindUnknown`): what it did to a dispatch is not known, so it is not skipped |
| The copy of a tail cannot be written or synced | Refuses. The log still holds the tail |

Then, once the log is read: every dispatch the kept log holds and no
entry resolves is ended `no_answer`, with a failure record (cause
`worker_server_restarted`), and its failure operation is submitted
once the server runs (`recovered_end`). Its worker is not run, whether
it had not started, was running, or had ended and the operation it
named had not committed (`worker-operations.md`, decision 1, ruled
2026-12-13). Until 2026-12-17 the start ran each such worker again.

**Why the marker alone is not enough.** After a process dies between
the log write and COMMIT, the marker says rightly that the entry did
not commit. But the entry is still in the log, and once a later worker
transaction moves the marker past its number, the next start would
read it as committed. The cut makes the decision permanent at the
start that makes it.

**Setting aside is safe to interrupt.** Nothing is written to the
database during recovery. The steps are: write the copy, sync it,
rename it to its final name, sync the directory, cut the log, sync the
log (`set_aside_steps`, asserted in that order at compile time). The
copy's name is made of where the tail began, its length and a checksum
of its beginning, so doing it again writes the same file and another
tail never replaces it. Until the directory is synced the log is
untouched and the next start does all of it again; from then on the
copy is on disk.

**The copy never takes part in recovery.** It does not begin with a
root entry, so it is refused as a log (`error.NotALog`), and no server
opens a path it did not derive from `--db`.

### What it rests on

Four things, none of which a start can check. Each is asserted where
it is made true, so a change to the order of execution fails a test
instead of quietly breaking recovery:

| Assumption | Where it is held |
|---|---|
| One transaction at a time | `Server.mutation_turn`, `handle_lock`; `Wal.op_uncommitted`: no entry is prepared while the one before it awaits its COMMIT |
| An entry is logged only after its SQL and its marker succeeded | `Wal.commit_prepared` is the only way to write a transaction's entry, and asserts a transaction is open; `transaction_rolled_back` asserts nothing was written |
| A COMMIT that fails stops the process | `Storage.commit` panics |
| SQLite and the log each keep a prefix of what they were given | Not ours to assert. `Wal.disabled` keeps our side of it: a log that failed a write takes no later one |

The marker only moves forward (`log_marker_advance` asserts it, and
the UPDATE refuses to move it back).

What a start verifies is exactly this: the root carries the database's
lineage, the chain from the root is unbroken as far as it is read, and
the entry at the marker's number is the one the database committed. It
does not show that the database holds every plain mutation the log
holds.

### What it does not do

- **A dispatch that was never logged cannot be recovered.** While the
  log cannot be written, and after a machine failure that took the
  log's end, the database may hold committed worker work the log does
  not. The server says so; it cannot say what. What a dispatch was is
  only in its entry.
- **Acknowledged transactions can be lost.** Neither file is synced
  per commit. A process that dies loses nothing; a machine that fails
  can lose the last seconds of both files, after the client was told
  success. (Still true of a plain mutation. A dispatching one keeps
  its entry since 2026-12-23, and its transaction once its run is
  sent.)
- **An effect outside can outlive its transaction.** A worker that
  charged the card, followed by a machine failure that took the
  order's row and the dispatch's entry, leaves a charge with no order.
  An idempotency key keeps a person's retry from charging twice. It does not undo an
  effect whose row is gone. (Closed on 2026-12-23: a run is sent only
  once the transaction that dispatched it is on the disk.)
- **Not every divergence after a restore is seen.** Two files of one
  lineage that went separate ways are refused when the log holds an
  entry at the marker's number and it is another entry. When the log
  holds none there, the start cannot tell that from a log that lost
  its end, and reports missing work.
- **A set-aside tail after a restored older database can be long.**
  Everything from the first worker entry the older database does not
  hold goes aside, plain mutations among it.
- **Plain mutations lost from the log leave no trace** unless a worker
  transaction was lost with them.

### How it was checked

- **A model** (`selective-marker-model.py`): 100,000 schedules each.
  As the server was: a worker ran for a transaction not in the
  database in 70,824, and a completion was held as done without its
  writes in 26,590. With the marker and the log left alone: 55,573 and
  23,086. With the tail set aside: 0 and 0.
- **The implementation, case by case** (`src/wal_recovery_test.zig`):
  each failure the model names, on real files: an uncommitted
  dispatch, an uncommitted completion, the marker moving past a stale
  entry's number, a log that could not be written followed by more
  commits, a restored older database, a diverged log, a deleted log,
  an unreadable end, another database's log, a row changed from
  outside, a marker SQLite refuses. Setting aside is stopped after
  each of its steps and started again (the process died), and again
  with what a machine failure could take at that step removed by hand.
- **The server's own commit path** (`src/sim_sidecar_workers.zig`): the server
  dies at the COMMIT of a dispatching request and of a completion; a
  refused marker fails the request; a log that cannot be written is
  reported at the next start.
- **A fuzzer** (`src/wal_recovery_fuzz.zig`, in the smoke run and the
  continuous one): random schedules of transactions, process deaths at
  each point, a log that stops, machine failures that cut each file
  separately, restored copies, deleted and foreign logs, and recovery
  interrupted at a random step, on SQLite and the log file. The
  database is the oracle: after every start no worker entry is in the
  log without its transaction, pending is exactly what the kept
  entries say, missing committed work is reported, and no start on one
  history is refused.
- **Planted bugs**: recovery without the cut, without the checksum
  comparison, without the lineage comparison, reusing numbers under
  the marker, silent about missing work or gaps, the marker written
  after the entry, no marker at all, a cut without a copy. Each fails
  a test.

Not testable from a test: that `fsync` reaches the disk. The order of
the syncs is fixed in code; what they are worth is the file system's.

### What it costs

Through the real sidecar, as built: a scaffolded TypeScript project
with a plain insert, an insert that dispatches a worker, the worker
(it answers at once) and its completion handler, which updates the
row (measured when a worker had a completion handler; since 2026-12-17
the operation the worker names does that, in two trips). So a worker request is two transactions that each write the
marker, plus the trips to the sidecar. 64 connections, 100,000
requests, ReleaseSafe, ext4 on NVMe, one sidecar process, a machine
with other load. Medians of five alternating runs against the commit
before the marker; the range of the runs is in brackets:

| Requests that dispatch a worker | req/s before | with the marker | p99, before and with |
|---|---|---|---|
| 0% | 20,100 [19,100 to 28,000] | 19,300 [18,100 to 25,000] | 20 ms, 21 ms |
| 1% | 17,900 [16,100 to 18,900] | 19,400 [18,800 to 20,000] | 22 ms, 19 ms |
| 5% | 19,100 [15,900 to 19,400] | 17,800 [9,200 to 19,000] | 20 ms, 21 ms |
| 10% | 17,300 [10,200 to 17,800] | 17,700 [13,300 to 18,300] | 21 ms, 20 ms |
| 25% | 16,800 [15,000 to 17,700] | 15,400 [14,800 to 15,700] | 20 ms, 21 ms |
| 100% | 12,900 [12,200 to 13,400] | 9,900 [9,400 to 10,100] | 21 ms, 22 ms |

Up to 10% the two cannot be told apart in this noise. At 25% the
marker costs about 8%, and when every request dispatches a worker,
about 24%. The median request took 1.5 ms in both up to 10%, and 2.6
against 2.9 ms at 100%; the slowest was about 90 ms in both. Every
worker ran and completed in every run, and none was refused. The log
is 16 bytes longer (the lineage).

The prototype measured earlier, without a sidecar (a share of
create_product requests also writes a row and the marker, and a second
transaction completes it; 64 connections, 200,000 requests):

| Requests that dispatch a worker | req/s without | with the marker | pages journalled per request |
|---|---|---|---|
| 0% | 21,400 | 21,800 | 1.29, 1.29 |
| 1% | 20,600 | 21,100 | 1.30, 1.32 |
| 5% | 19,700 | 19,200 | 1.33, 1.43 |
| 10% | 18,900 and 18,300 | 18,800 and 18,900 | 1.38, 1.58 |
| 25% | 17,200 and 17,500 | 13,700 and 15,300 | 1.53, 2.04 |
| 100% | 12,300 | 8,700 | 2.28, 4.28 |

The cost is one more page in SQLite's journal for each worker
transaction (the dispatch and the completion each write the marker's
page), so checkpoints, which come once per thousand pages, follow the
last column. A mutation that touches no worker writes nothing more
than before.

**Replay at startup is a separate decision, and not taken.** Applying
a logged entry whose commit failed would make the log the record of
what was accepted, where today it is a record of what ran: an order
whose transaction failed would be created by the restart and its
payment worker run. It also cannot live with "keep running when the
log cannot be written": operations accepted in that time are in the
database and not in the log, so the log is not the whole history and
nothing can be rebuilt from it alone.

## Decision: exactly once through a machine failure (2026-12-23)

Adopted (owner, 2026-12-23: "Full"; worker gaps PR E). A dispatch
is run at most once, resolved exactly once, and its failure recorded
exactly once in the database, through a machine failure (power, the
kernel, the VM host) as through a process's death. Before, a machine
failure could lose a dispatch the database kept (it never ran nor
ended), record a failure twice, or leave a worker's effect outside with
no transaction that dispatched it. Built in `src/framework/wal.zig`,
`src/framework/storage.zig` and `src/framework/server_workers.zig`.

### The syncs

| Sync | When | Without it, after a machine failure |
|---|---|---|
| The log, with everything written before it (`fs_sync`: `fsync`, `F_FULLFSYNC` on macOS) | A worker's entry (one that dispatches, kind 1, kind 4) is written, and before its COMMIT (`Wal.commit_prepared`) | **Lost:** the database keeps a transaction that dispatched and the log loses its entry: the dispatch never runs nor ends (the start says committed worker work is missing). **Twice:** the database keeps the failure operation's transaction and the log loses its entry 4: the start ends the dispatch again, and the failure is recorded twice |
| SQLite's journal, the `-wal` file (`SQLITE_FCNTL_JOURNAL_POINTER`, then its own `xSync`, `SQLITE_SYNC_FULL`) | Before a run's CALL is sent, when a worker's transaction committed since the last such sync (`Storage.worker_commits_sync`): one for every run sent in that poll, none when they are durable already | **Orphan:** with `synchronous=NORMAL` a COMMIT reaches the journal's file and not the disk. A run could start and act outside, and the machine then lose the transaction that dispatched it: the start sets the dispatch aside, and the charge has no order and no record |
| The log, for the runs' ends (entries 3 and 5) | At the end of a tick, when one was written since the last sync (`Wal.ends_sync`, `Workers.ends_sync`); none when a worker's transaction synced them in between | **An end lost:** a run that named its operation (with the charge's id), or named none, ends `no_answer`, and its failure operation records a failure that did not happen |

And at a start the log is synced before it is read, as TigerBeetle
syncs its data file at open: a process that died left its writes in the
kernel's cache, and a start must not decide on bytes a machine failure
can still take. `PRAGMA fullfsync` and `checkpoint_fullfsync` make
SQLite's own syncs reach past the drive's cache on macOS.

`PRAGMA synchronous=FULL` for worker transactions only was not
possible: it cannot be changed inside a transaction, and whether a
transaction dispatches is known only after its handle ran in it.
`FULL` for every transaction would put a sync on every request.

A sync of the log that fails turns the log off, as a failed write does
(`Wal.disabled`), the entries since the last good sync in doubt: after
a failed `fsync` the kernel may have dropped the pages it could not
write, and a second `fsync` can report success for them, so none is
tried. A file that takes no sync (a special file, some FUSE file
systems: EINVAL) is such a failure, not a crash (`wal.fs_sync`). A
worker's transaction whose sync failed is rolled back (`log_off`). A
sync of the journal that fails stops the process, as a COMMIT that
fails does.

### Per run, and per ordinary request

| | Syncs |
|---|---|
| A request that touches no worker (read or write) | **none**. Its entry is written and not synced: the next sync, or the kernel's writeback, takes it to the disk |
| A request whose handle dispatches | 1 of the log, before its COMMIT (one for up to four dispatches of one handle) |
| A run | at most 1 of the journal, before its CALL, shared by the runs sent in one poll |
| A run's end (entry 5, or 3) | at most 1 of the log a tick, shared by every end of that tick |
| The operation it named, or its failure operation | 1 of the log, before its COMMIT |

So about three to four syncs a run, two of them its own. Asserted: a
worker's entry is synced before `commit_prepared` returns `written`,
and again at `transaction_committed`; every run's CALL is sent only
when `Storage.worker_commits_durable()`; at the end of every tick of
the worker lifecycle fuzzer no end waits for its sync. Counted, in a
simulation test (`sim_sidecar_workers.zig`): three ordinary requests
make no sync; a run makes three of the log and one of the journal.

### A start keeps the runs' ends behind a lost transaction

A machine failure can take a worker's transaction from the database
(its COMMIT not synced) while the log, synced before that COMMIT, keeps
its entry and what came after it. The start cuts the log at the first
worker entry past the marker, as before: every transaction after it
was lost with it, as the database keeps a prefix of its commits. But
entries of no transaction were not: that a run named none (3), how a
run ended (5), that a dispatch came to nothing (2, written by version
4). They say what happened outside the database. Until 2026-12-23 they
went aside with the tail, and a run that had named its operation ended
`no_answer` at the start: a false record of a failure.

Now, of the tail's whole entries, those of no transaction about a
dispatch the kept entries made and leave unresolved are applied to the
pending index, and the last of each dispatch (its resolution, which is
final; else its last end, which supersedes an earlier one) is written
back after the cut, renumbered from the place of the entry that did
not commit and chained after the kept ones (`Wal.tail_kept`,
`Recovery.tail_kept`). The copy set aside holds the whole tail, as
before. One write at the cut (`log_rewrite`, a step of
`set_aside_steps` after the copy is on disk and before the cut), then
the cut after them, then the log's sync. A process that dies between
the write and the cut leaves the kept entries and then what is left of
the old tail, which chains to nothing: the next start keeps the
entries and sets the rest aside. A machine failure before the log's
sync can tear them: the next start sets the torn ones aside, and their
dispatches end `no_answer`, as before this step existed. Never a
second record: nothing that resolves twice, and no dispatch, is
written back.

At most one entry for each place of the pending index, of at most a
`run_ended` entry's size: 32 × 4,214 bytes, a static buffer.

### What it rests on

- **A sync reaches stable storage.** `fsync`, and `F_FULLFSYNC` on
  macOS, are what the drive and the file system say they are. A drive
  that acknowledges a flush of a cache it does not keep through a
  power loss (some consumer SSDs), a hypervisor that ignores flushes
  (`cache=unsafe`), or a network file system that does not pass them
  on breaks this, as it breaks every database on it. On macOS a file
  system that refuses `F_FULLFSYNC` gets `fsync`, as TigerBeetle and
  SQLite do: its drive keeps what its cache keeps.
- **Each file keeps a prefix.** After a machine failure the log keeps
  its bytes up to a point at or past its last sync (a torn end is set
  aside), and SQLite its commits up to one at or past its last sync
  (its journal's checksums). Not checked: asserted where we make it true.
- Everything "What it rests on" says for the marker.

### What it does not do

- **Undo a worker's effect.** A run that acted outside before the
  machine failed stays done. If the server had its end for a tick, the
  start submits what it came to; if not (the run was out, or its answer
  had just arrived), the dispatch ends `no_answer`, and its failure
  operation records a failure for a run that may have succeeded
  outside: once. Keep the idempotency key you can look up at the
  service.
- **Keep an acknowledged request whose run had not started.** A
  dispatching request's transaction is on the disk once its run is
  sent, not when its client is answered: a machine failure in between
  can take the order and its dispatch, after the client was told it was
  saved. No worker ran for it, and nothing outside happened. Every
  other mutation can be lost the same way (`synchronous=NORMAL`).
- **Keep a failure operation that ran for a dispatch a start ended
  unrun**, when the machine then takes that dispatch's transaction:
  both go, as the database keeps a prefix of its commits.
- **Survive a second machine failure during recovery's write-back**
  without degrading: the ends it was writing back end `no_answer`.
- **Cost nothing for workers.** Each sync blocks the event loop (the
  log is written by blocking calls, as before). Measured below.

### How it was checked

- **The worker lifecycle fuzzer** (`src/worker_lifecycle_fuzz.zig`)
  fails the machine now and then, between two ticks or at a COMMIT in
  the middle of one, and once in every seed: the log keeps its bytes up
  to a random point at or past its last sync (`Wal.size_synced`), and
  the database, in memory, becomes its image at its last journal sync,
  at a COMMIT since (one kept, drawn uniformly), or stays (`Durability`,
  `sqlite3_serialize`). Then a server starts on them, and the model is
  rebuilt from what it recovered, checked against what the model knew:
  no committed worker work missing (lost); no dispatch gone whose
  worker ran (orphan); every end and resolution of no transaction the
  server had synced is what the start holds (an end lost or set
  aside); and I5 after it, at every resolution and at the end (twice).
  Each of the four was shown to fail when its sync or the scan's fix is
  taken out, and to pass with it: without the log's sync before a
  worker's COMMIT, seed 1 (lost), and seed 6 with that check off
  (twice: a dispatch's failure recorded in two rows); without the
  journal's sync, seed 1 (orphan); without the ends' sync, seed 2;
  without the start keeping a tail's ends, seed 1. With all of them,
  seeds 1 to 400 of 10,000 steps pass. Seed 361 broke the log between
  an end's write and its sync: `std.posix.fsync` took the EINVAL of a
  file that takes no sync for unreachable, and `fs_sync` now returns
  it as an error.
- **The recovery fuzzer** (`src/wal_recovery_fuzz.zig`) checks, at
  every start that sets aside a tail behind a worker entry that did
  not commit, that exactly the ends it must keep are kept (every seed
  fails without it), and that an interrupted recovery writes the same.
  Seeds 1 to 300 pass.
- **Case by case** (`src/wal_recovery_test.zig`): a database that lost
  a worker transaction with runs' ends after it in the log; the process
  dying after each step of setting aside with entries kept; the kept
  entries torn by a second machine failure.

### What it costs

Measured on a VM (4 cores, ext4 on a virtio disk), the builds before
and after, `-Drelease`, medians of alternating runs. A sync there takes
about 62 µs alone (p99 144 µs), more under load: the log's `fsync`
commits the file system's journal, and with it what SQLite wrote.

Ordinary requests (the reference app, native handlers, `tiger-web
benchmark`, 64 connections, 100,000 requests, `create_product:80,
list_products:20`, five alternating runs): 16,004 req/s before and
16,271 after. Counted with `strace -c`: the same `fsync` calls (SQLite's
checkpoints), and one more at the start (the log's).

Through the real sidecar (a scaffolded TypeScript project: a plain
insert, an insert that dispatches a worker, the worker naming an
operation at once, that operation updating the row; 64 keep-alive
connections; 10,000 requests, 5,000 when all dispatch; three
alternating runs):

| Requests that dispatch | req/s before | after | runs/s before | after | p99 before, after |
|---|---|---|---|---|---|
| 0% | 10,737 | 10,413 | | | 16 ms, 17 ms |
| 10% | 4,547 | 2,777 | 442 | 286 | 37 ms, 55 ms |
| 25% | 3,931 | 2,049 | 974 | 522 | 45 ms, 80 ms |
| 100% | 2,165 | 893 | 2,116 | 892 | 74 ms, 164 ms |

About 3.2 `fsync` calls a run (`strace`, at 100%). Every one blocks the
event loop, and every request with it: at 10% of requests dispatching,
the requests that do not dispatch are slower too. Before, at 100%, 1.7%
of the requests that dispatch were refused for room (more dispatches
than places); after, none (they come slower).

What would take the cost off the event loop, not built: a log
preallocated and synced with `fdatasync` (no journal commit of the
file system per sync, TigerBeetle's data file), and a sync submitted to
the IO (`io_uring`) while the transaction waits in a stage of its own,
which this server's one SQLite connection, holding the transaction
open, makes hard (a read in between would see its writes).

## Investigated: backups, restores and histories that part (2026-12-05)

Asked by the owner: what happens to a database and a log that were
copied, put back, or mixed. Nothing here is built. The server is as
the decision above left it.

**The model** (`restore-divergence-model.py`, 3,000 schedules per
case) extends the first one with copies taken while the server runs,
one file put back without the other, and a copy that is started
elsewhere and runs on. It keeps the truth beside the files (which
start each entry was made under, and what each file held then), so
every pair a start is given is one of three things: one history;
parted, with no worker's work in question; parted, with a worker's
work in question (the log holds a worker entry at or under the marker
that the database does not have, or the two have different entries at
one number). All files are of one lineage, so the lineage comparison
sees nothing.

What the server as built does with them:

| Put back | One history | Parted, a worker's work in question |
|---|---|---|
| Both, copied while the server was stopped | 3,000 of 3,000 start, nothing wrong | none arise |
| Both, copied while it ran, database first | 2,855 start, nothing wrong | 113: 82 refused, 22 wrong, 9 harmless |
| Both, copied while it ran, log first | 2,809 start, nothing wrong | 108: 78 refused, 24 wrong, 6 harmless |
| The database alone, from a copy | 2,673 start, nothing wrong | 237: 232 refused, 4 wrong, 1 harmless |
| The log alone, from a copy | 2,602 start, nothing wrong | 269: 20 refused, 193 wrong, 56 harmless |
| The database of a copy that ran elsewhere | 452 start, nothing wrong | 2,107: 1,257 refused, 671 wrong, 179 harmless |
| The log of a copy that ran elsewhere | 439 start, nothing wrong | 2,168: 1,258 refused, 689 wrong, 221 harmless |

"Wrong" is a worker run for a transaction the database does not hold,
or a dispatch held as completed without its completion's writes. Pairs
that parted with no worker's work in question (32 to 441 per case)
all started with nothing wrong.

What that says:

- **Files of one history are never refused and never go wrong**,
  whichever was copied first and whichever is put back. That part of
  the design holds.
- **A copy can hold a future that no longer exists.** A machine
  failure takes the last seconds of both files, and the server goes
  on, giving the next entries the numbers the lost ones had. A copy
  taken before the failure still has the lost ones. Put one file of
  it beside the other file as it is now, and the two disagree. That
  is also how a pair copied while the server ran can be bad: the
  machine failed between the two copies.
- **The check at the marker catches this only when the log reaches
  the marker's number.** A log that ends before it is taken for a log
  that lost its end, the start goes on, and the log's older worker
  entries, which the database never committed, count as committed.
  That is the one line in "What it does not do" ("Not every
  divergence after a restore is seen"), and the model gives its size:
  most pairs with an older log, about a third with a copy that ran
  elsewhere.

**A candidate, not built: name each start.** Every start writes one
entry to the log and one row to the database, holding a random id for
the run, the id of the run before it, and the number the run began
at. Nothing is written per request. A start refuses when:

- a run both files know has another predecessor in each, or the log
  meets the runs in another order than the database;
- the log has an entry of a run the database knows, numbered at or
  after the number at which the next run the database knows began;
- the log goes on into runs the database does not know, and the
  database's marker names a number in them.

In the model, of the same seven cases: files of one history all
start, as now; every pair with a worker's work in question is
refused, except 2 of 177 with an older log, which start and are
harmless; nothing goes wrong in any schedule. It also refuses about
half of the pairs that parted with no worker's work in question (92
to 764 per case), which start today without harm: those are files of
two starts, and it cannot know that no worker stands between them.
What it would cost: a log entry and a database write at each start,
a new log format version, one small row per start kept for the life
of the database (or a bound on how far back a copy may be put back),
and tests of the kind the marker has. It does nothing for plain
mutations, like the marker.

**What can be said to an operator today**, and is in the guide
(`build-dev-deploy.md`, "Backups"):

- Copy both files, and put both back. One file from a copy beside the
  other as it is now is the case that goes wrong.
- A copy made while the server is stopped, or a snapshot of the file
  system that takes both at one instant, is always a pair of one
  history.
- If the server runs during the copy: the database first (through
  SQLite, not `cp`: the database is in WAL mode and has two files),
  then the log. The log then holds everything the database does, and
  what it holds beyond that is set aside at the start. The other
  order starts too, but leaves the database with worker work the log
  does not record: those workers never run. If the machine failed
  between the two copies, make the pair again.
- A copy that will run somewhere else (a staging clone) must not send
  a file back. Start it without the log: it begins its own.

## What the framework guarantees

1. If the WAL entry survives and its transaction is in the database,
   the dispatch resolves, by exactly one entry of one of three kinds:
   the named operation committed (`completion`), the failure operation
   committed (`completion_failure`), or the run named none
   (`run_named_none`). A worker's failure is recorded in the
   application's state exactly once: by its failure operation's
   writes, in the transaction of entry 4.
2. The pending index is rebuilt from the WAL at startup. A dispatch
   whose run's end the log holds (entry 5, `run_ended`) keeps that end,
   and what it came to is submitted; any other is ended `no_answer`.
3. A worker's function runs at most once for a dispatch, and at most
   one operation submitted for it commits. Nothing is retried by
   itself: only the operation that records a dispatch's outcome (the
   one its run named, or its failure operation) is sent again, until
   it commits.
4. The scanner checks at build time that every worker names its
   failure operation (`// failed`) and its timeout.
5. Guarantees 1 and 3 hold through a machine failure too (since
   2026-12-23): a worker runs only for a dispatch whose transaction is
   on the disk; no transaction that dispatched or resolved a dispatch
   survives without its entry; and a run's end the server had for a
   tick survives. What it rests on, and what it does not do: "Decision:
   exactly once through a machine failure".

Guarantee 1 has no limit of its own since 2026-12-23 (`worker-gaps`).
A failure operation that does not commit (its handle threw, its answer
or a write was refused) is **held**: not sent again by the code that
refused it, nor resolved; a request process with other code
(`handlers_fingerprint`), or a restart, sends it again. One lost to
the infrastructure (its process ended, the time limit) is sent again,
and held at the second loss. Before, the dispatch was ended by entry 2
(`dead_dispatch`), with a failure record and an error, and the
application never learned of the failure; entry 2 is still read (a log
of format 4), and never written.

Until 2026-12-17 a completion handler ran for every resolved dispatch,
and one cut off before it answered was delivered again, up to
`worker_completion_deliveries_max` times.
