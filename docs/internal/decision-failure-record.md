# Decision: the failure record

Decided by the owner on 2026-12-12 (`docs/plans/developer-primitives.md`,
"The failure record: decided 2026-12-12"), built the same day. For
users: `docs/guide/failures.md`. Code: `src/framework/failure_record.zig`
(the file), `src/framework/server_failures.zig` (the server's side),
`src/failures_command.zig` (`tiger-web failures`).

## Why

The failure page tells a user nothing on purpose (`decision-teapot.md`),
and a worker's completion is told only that its worker did not return
(`ctx.outcome`), never why. Both are sound only if the why is kept for
the developer. Before this, it was one line in the server's log and one
in the sidecar's output, kept as long as the operator kept them.

## Where

A file of its own beside the database, `<db>.failures`, and one line in
the server's log per failure.

- Not a table in the project's database: the database may be what
  failed, and a failed transaction is rolled back before anything can
  be written in it.
- Not the write-ahead log: failures would become permanent history,
  and the log would keep users' inputs for ever.
- TigerBeetle has no counterpart: its inputs are durable before they
  run, so it never keeps one that did not commit.

## What

The file is a ring of fixed slots behind a 4 KiB file header (magic,
format version, slot count, slot size, frame size, checksum). A slot is
a 4 KiB header and room for two frames (`2 * protocol.frame_max`, 512
KiB). Record `sequence` goes to slot `sequence % N`, over the oldest.

A slot header holds the reference, the sequence, the operation's time,
its wire value and the registry checksum it belongs to, the protocol
version, the kind of operation (request, worker completion, cron,
stream, worker run), the stage it was given up in, the cause and its
kind, what the user was told (nothing applied, failed, saved but not
shown) and, when saved, the log entry that holds what was applied,
and which of its operation's CALLs the frames are (`call_number`, from
1; 0 when none was sent). A
worker's run or completion adds its dispatch (log entry and index) and
attempt. The sidecar's failure text follows, at most 1,024 bytes. Two
checksums: one of the header (which covers the second), one of the
frames.

With inputs kept, the frames are the exact CALL the server sent and the
answer that came back. The CALL holds everything a handler is given
(time, visitor, user, id, body, every query's rows), so it is the record
replay needs, with no format of its own. It holds the operation's random
seed too (protocol 13, `decision-handler-random.md`): a kept CALL
reproduces every value the handlers drew, and is as sensitive as they are.

## The reference

128 random bits from the server's random source, taken when a slot is
taken, as its time is; never zero. It is on the failure page, at the
start of every log line about the operation (`ref=<32 hex digits>:`),
and in the record. It says nothing about the application and does not
open the record to whoever holds it. In a simulation it comes from the
seed, so a run is the same for its seed.

A worker's run holds no slot. It takes a reference of its own when its
CALL is sent, kept in memory beside the run
(`WorkerDispatch.Entry.reference`), so the lines about its deadline or
its process ending, which come before any completion, carry it. It is
not in the log of writes or on the wire: a run sent again after a
restart takes a new one. This was the smallest choice that needs no log
or wire change. The completion that follows has its own reference, as
every slot does; the two are joined by the dispatch and attempt both
records name.

## What production keeps, and why

Diagnostics by default; exact inputs only when asked for
(`--failures-inputs`). Keeping bodies and rows makes a failure
replayable and puts users' data in a file. That is about whose data it
is, not about disk. `tiger-web dev` passes `--failures-inputs`: on a
developer's machine the data is the developer's own. The file is made
with mode 0600.

`--failures=<N>` sets the slots, 256 by default, at most 16,384; 0 keeps
no file. The slot count is part of the file's shape: a file of another
shape, version or magic is moved aside (`<db>.failures.aside-<size>-<checksum>`),
never deleted, and a new one begun.

## Size and sparseness

Each slot holds the largest record whole, so nothing is cut and a
developer has nothing to declare. The file is made at its full logical
size with `ftruncate` and never preallocated: a slot costs disk only
once written, and only the bytes written.

- 256 slots are 132 MiB of logical size.
- A record without inputs is one 4 KiB write: 1 MiB when all 256 are
  written.
- With inputs a record is 4 KiB plus its frames, at most 516 KiB: 129
  MiB when every slot holds the largest.
- A server that never fails keeps the file header and nothing more.

## Writing, and its bound

One positioned, blocking write per record (`pwritev` of header and
frames), no sync. Nothing that fails it stops the server or keeps a
request from being answered: a write that fails is counted and said
once per start. A torn write spoils only its own slot: its header does
not check, and the reader skips it. A header that checks in a slot its
sequence does not name is not this writer's and is skipped too. At
start one scan of every slot header finds the newest sequence.

Measured on 2026-12-12 on the owner's machine (NVMe, ext4, page cache,
no sync), 1,000 positioned writes into a sparse file of 256 slots:

| Record | p50 | p99 | max |
|---|---|---|---|
| 4 KiB (no inputs) | 0.7 µs | 3.9 µs | 13 µs |
| 4 KiB + 512 KiB (the largest with inputs) | 46 µs | 95 µs | 150 µs |

A tick is 10 ms. At most 8 records are written per tick
(`failure_records_per_tick_max`), which keeps records under a tenth of a
tick in the worst case: 1 ms / 125 µs = 8. That is 800 failures
recorded a second, more than a healthy server sees. Past it a failure
is still answered and logged, and its record is dropped and counted,
with one line per tick that dropped any.

## Opening at start

- A path that cannot be opened or made (a directory the server cannot
  write), or one that names something other than a regular file, stops
  the start. That is the operator's mistake, and said at once it is
  fixed in a minute. Running without a record would surface only when
  the first failure needs one.
- A full disk or a spent quota while the file's header is written does
  not stop the start. The server runs without a record, as it does when
  a later write fails, and says so. The next start moves the unfinished
  file aside.

## Kinds and causes

The kind decides what a failure says about who is at fault:
`application` (the project's code), `infrastructure` (the server or the
machine), `limit` (a limit of the framework's that a correct sidecar can
reach), `protocol` (an answer no correct sidecar gives). Each site that
gives up names a cause; `kind_of` maps each to its kind.

| Cause | Kind | Where |
|---|---|---|
| `sidecar_failed` | application | the sidecar answered with the failure flag (a handler threw) |
| `query_failed` | application | a prefetch query failed |
| `write_failed` | application | a handler's write failed; rolled back |
| `worker_failed` | application | a worker's run threw |
| `answer_over_limit` | limit | an answer over a server limit a correct sidecar can reach |
| `handle_refused` | limit | a Zig handle's writes or dispatches over a limit |
| `page_too_large` | limit | a Zig render's page over a response |
| `worker_result_too_large` | limit | a worker's result over `worker_result_max` |
| `worker_queries_too_many` | limit | a worker asked more than `worker_queries_max` queries |
| `worker_deadline` | limit | a worker's run passed its own timeout |
| `answer_violation` | protocol | an answer that breaks the protocol |
| `commit_failed` | infrastructure | a revocation or the log's marker not written |
| `no_room` | infrastructure | no room now (pending index, large response buffers) |
| `no_log` | infrastructure | a dispatch with no log to record it |
| `send_failed` | infrastructure | the CALL not sent |
| `sidecar_closed` | infrastructure | the sidecar's connection closed with the CALL unanswered |
| `time_limit` | infrastructure | no answer in time; the process killed |
| `worker_process_ended` | infrastructure | a worker's run cut off by its process ending |

## What is recorded

Every operation the server gives up on gets the one log line; these get
a record:

- A request answered with the failure page, and a stream's first render
  that fails (its client is told to ask again and shown nothing).
- A stream's re-render that fails.
- A worker's completion that does not commit.
- A cron's run that fails, including one whose CALL never went out (its
  query failed, or the send failed).
- A worker's run that did not return: one record per run, never per
  delivery of its outcome.

Not recorded, each on purpose:

- A worker's completion or a cron's run refused for room the server
  lacks now: not a failure. The completion is delivered again; the cron
  runs again without counting a failure. Its line says so.
- A completion whose CALL could not be sent: its outcome is still
  pending and is delivered again.
- A request answered without a slot (no sidecar ready, every slot
  stuck): it has no reference, its page none, and no record.

## Workers

A worker talks to the outside, so it is never replayed; its record
explains. A run that threw, returned too much, asked too many queries,
passed its deadline or lost its process leaves one record, with its
dispatch, its attempt (the runs started so far), the cause, and, when
it threw, its text. A run's record keeps no frames: deferred below.

## Every call, in development (decided 2026-12-12)

Replay gives a recorded CALL to the sidecar again and compares its
answer with the recorded one, byte for byte: the check for what the
build and the sidecar's guard cannot catch, such as state kept at the
top of a module (`decision-handler-determinism.md`). That needs
successes recorded too, not only failures.

- **The flag.** `--failures-calls` keeps a record of every CALL of a
  slot that the sidecar answered and the server took; it implies
  `--failures-inputs`, as a call record is its frames. Off by default:
  production is unchanged. `tiger-web dev` passes it with
  `--failures=4096` (`failure_record.slots_development`, its reasoning
  beside it: 2.0 GiB logical, about 144 MiB of disk for 4,096 records of
  a 2 KiB CALL and a 30 KiB page, 16 MiB of headers scanned at start).
- **One record per CALL, the same file and format.** A call record has
  outcome `answered`, no cause and no kind (0 in the file), and the
  stage its CALL waited in (`route_prefetch_pending` or
  `handle_pending`). A request of two round trips, or one whose route
  was rerouted, has two CALLs: each gets a record, under the one
  reference, numbered 1 and 2, so the route and prefetch trip can be
  replayed as well as the handle and render trip. Only the slot's last
  CALL survives in shared memory, so the first is recorded before the
  second is written over it. Completions, crons' runs and streams'
  re-renders are recorded the same way. A worker's run is not: it is
  never replayed. Format version 2; a file of version 1 is moved aside.
- **When.** Not when the answer is taken: the operation can still fail
  after it (its writes, its queries, the mutation turn's wait), and its
  failure record holds that same CALL. A CALL is recorded when the
  server is done with it and nothing failed it: just before the
  operation's next CALL is written over it, or at its commit, the last
  step that can fail. So a CALL has one record, a call record or the
  failure of the operation that held it, never both, and the last
  trip's record names the log entry its writes went into
  (`applied_op`, `applied_checksum`). A request whose client goes while
  its answered route trip waits for the mutation turn is recorded as
  answered there.
- **Successes share the ring.** In development a success can push an
  old failure out. The larger ring bounds that: at ten calls a second
  4,096 slots hold seven minutes; a load test against `dev` goes round
  it in seconds.
- **The per-tick bound is shared.** At most 8 records a tick, calls
  and failures together; past it a record is dropped and counted, as
  before. A developer's clicking makes a few calls a second, far under
  800 a second; a load test against `dev` drops some, and its
  failures may be among them, which is said in the tick's line. Not
  changed: nothing measured asks for it.
- **Reading.** `tiger-web failures <db>` lists failures only, as
  before; `--calls` lists the call records too, marked `call <n>` with
  their stage. A reference shows every record of it, oldest first.
  `--raw` writes one record's frames: the reference's one, or, when it
  has several, the one `--call=<n>` names (it refuses to guess).

## What replay will and will not be

Replay is not built. When it is, it reproduces route, prefetch, handle
and render when they depend only on what they were given: the CALL
holds all of it. A module-level variable, a read of the environment, or
a helper the build's check does not read breaks it without a word. A
record run against newer code is a regression test, not a
reproduction. Zig handlers are given no frame, so they have no replay.

## Reading it: `tiger-web failures`

`tiger-web failures <db> [<reference>] [--raw]` lists the records newest
first, or shows one in full by its reference or a prefix of at least 8
of its digits, with the CALL decoded. `--raw` writes the frames' bytes.
It only reads, so it runs beside a server, and on a file moved aside
(read with as many slots as its size holds when its header does not
check). It needs no project: an operation is its wire value, with its
name when the record's registry is the binary's own.

`failure_record_fuzz.zig` writes records, damages the file (torn writes,
zeroed, random and copied slot headers, a file cut short, a damaged file
header), and checks the readers and `open`: nothing crashes, no record
is returned that the writer did not write, every undamaged record is
returned exactly, and the newest undamaged record is found.

## Deferred, with why

- **The reference in the CALL frame, and in the sidecar's own lines.**
  A wire change, in both languages. The server's line holds the
  sidecar's failure text already.
- **Timestamps on log lines.** The record holds the operation's time;
  the log's format is the logger's, apart from this.
- **Requests counted per operation and outcome.** Separate from the
  record; the tracer counts records written, dropped and unwritten.
- **Replay** (`tiger-web replay <reference>`). The record is shaped for
  it.
- **A worker run's frames.** The run's CALL and RESULT are in the
  workers' shared memory, not a slot's; keeping them is a copy of up to
  two frames per failed run. Starts with replay of workers, which is
  refused above.
- **An annotation to bound what is stored**: every size is already the
  framework's limit, and a smaller bound would cut records that then
  cannot be replayed.
- **"Never keep this operation's inputs"** (a password form): matters
  only where production keeps inputs. Starts when someone turns that
  on.
- **A hash of the finished record beside the reference**: the reference
  finds the record. Starts with replay, if a record must be named apart
  from its request.
- **Keeping the first failures of a storm** apart from the ring. Starts
  if a storm is seen to overwrite its own cause.
- **Refusing module-level state in a handler at build**: the largest
  hole in replay; reads source, per language.
