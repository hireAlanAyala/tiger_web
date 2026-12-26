# Decision: the failure record

**2026-12-25: Datastar was deleted from the framework; the project's own
browser engine replaced it.** The notice below is the engine's notice,
one `kissly` event, and `items_undeliverable` is a navigation's of a
page without the engine.

Decided by the owner on 2026-12-12 (`docs/plans/developer-primitives.md`,
"The failure record: decided 2026-12-12"), built the same day. For
users: `docs/guide/failures.md`. Code: `src/framework/failure_record.zig`
(the file), `src/framework/server_failures.zig` (the server's side),
`src/failures_command.zig` (`tiger-web failures`).

## Why

The failure page tells a user nothing on purpose (`decision-teapot.md`),
and a worker's failure operation is told only how its worker ended
(`ended`: `threw`, `no_answer`, `operation_failed`), never why. Both are sound only if the why is kept for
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
version, the kind of operation (request, submitted, cron, stream,
worker run; kind 2 was "worker completion" until 2026-12-17, renamed
without a format change: a record written before reads as what it
was, a slot that resolved a dispatch), the stage it was given up in, the cause and its
kind, what the user was told (nothing applied, failed, saved but not
shown) and, when saved, the log entry that holds what was applied,
and which of its operation's CALLs the frames are (`call_number`, from
1; 0 when none was sent), the fingerprint of the handlers that
answered that CALL (`handlers_fingerprint`, below; format version 3),
and how long the CALL took (`call_ticks` and `call_tick_ms`, below;
format version 4). A
worker's run or a submitted operation adds its dispatch (log entry and
index) and attempt: 1 for a run and for the named operation, 2 for the
failure operation that followed a named one. The failure text follows, at most 1,024 bytes: the sidecar's
(what a handler threw), or, for `write_failed`, the database's
(`Storage.write_failure`: SQLite's message, which write, its SQL, never
its parameters; added 2026-12-13, `decision-application-rules.md`),
or the server's: for `query_several_rows` (which query, its SQL;
`server_prefetch.zig`), and for `status_unknown` and `get_writes` (what
the handle answered; `refusal_told` in `sidecar_answer.zig`). Two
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
its process ending, which come before any submitted operation, carry
it. It is not in the log of writes or on the wire. This was the
smallest choice that needs no log or wire change. The operation
submitted after it has its own reference, as every slot does; the two
are joined by the dispatch both records name.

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

## Size, and the disk reserved

Each slot holds the largest record whole, so nothing is cut and a
developer has nothing to declare. The file is made at its full logical
size with `ftruncate`.

- 256 slots are 132 MiB of logical size.
- A record without inputs is one 4 KiB write: 1 MiB when all 256 are
  written.
- With inputs a record is 4 KiB plus its frames, at most 516 KiB: 129
  MiB when every slot holds the largest.

**Production reserves the whole file (decided 2026-12-12).** Without
`--failures-calls`, `open` then reserves the file's whole size on the
disk with `fallocate` (mode 0), for a new file and for one of before:
mode 0 allocates blocks only where the file has none and keeps what it
holds, so a sparse file left by an older server is reserved with its
records whole. Before, the file was left sparse, and a full disk showed
when a failure was being recorded, the moment a record is most wanted.
TigerBeetle reserves its data file the same way when it formats it, so
that a full disk shows at start (`fs_allocate` in
`tigerbeetle/src/io/linux.zig`; ours is a copy of it,
`space_reserve`, with a spent quota added).

- **Development stays sparse.** With `--failures-calls` (`dev`: 4,096
  slots, 2.0 GiB logical, about 144 MiB written in a session) the file
  is not reserved: a development database may sit on a scarce disk, and
  whether a record is lost to a full disk there is the developer's
  trade on their own machine, not a production server's.
- **A reservation that cannot be made does not stop the start**, as a
  full disk never has: no room, a spent quota, or a file system without
  `fallocate` (or not Linux) is said in one warning, that records may
  be lost when the disk fills, and the server runs with the file as it
  is. Any other error (an I/O error, a file the server may not change)
  stops the start as a file that cannot be opened does.
- **Not TigerBeetle's fallback.** On a file system without `fallocate`
  TigerBeetle writes the file's last sector, which sets its size and
  reserves nothing more; the size is set here already. Writing the
  whole length to force the room would cost a write of up to 8.1 GiB at
  every start on such a file system, for room the warning names.
- **The cost.** 132 MiB of disk at the default, 8.1 GiB at the most
  slots, held while the server never fails. Storage is cheap; a record
  lost at the moment it is wanted is not.

## Writing, and its bound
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
- Without `--failures-calls` the file's whole size is reserved (above):
  a reservation that cannot be made is said and the server runs on.

## Kinds and causes

The kind decides what a failure says about who is at fault:
`application` (the project's code), `infrastructure` (the server or the
machine), `limit` (a limit of the framework's that a correct sidecar can
reach), `protocol` (an answer no correct sidecar gives). Each site that
gives up names a cause; `kind_of` maps each to its kind.

| Cause | Kind | Where |
|---|---|---|
| `sidecar_failed` | application | the sidecar answered with the failure flag, class `threw` (a handler threw); before protocol 26, any failure it answered |
| `sidecar_assertion` | application | the sidecar answered with the failure flag, class `assertion` (the SDK's `assert` not given true, caught or not), for a phase or a worker's run; it stops a server started with `--failures-on-page` once recorded (added 2026-12-25, protocol 26) |
| `query_failed` | application | a prefetch query failed; its text says so when the SQL asked for the clock or for randomness (2026-12-25) |
| `query_several_rows` | application | a prefetch's query for one row (`db.query`) found a second; its text names the query's key and its SQL (added 2026-12-25) |
| `write_failed` | application | a handler's write failed (a constraint, SQL SQLite cannot run); rolled back; its text names the constraint |
| `worker_failed` | application | a worker's run threw (class `threw`; before protocol 26, any failure it answered) |
| `refusal_unkept` | application | a handle refused (a status not `ok`) with writes or dispatches and no `keep: true`; none applied (added 2026-12-22) |
| `status_unknown` | application | a handle returned a status the build did not read in it (`App.operation_statuses`); none of its answer applied, its render not run; its text names the status (added 2026-12-25) |
| `get_writes` | application | a GET's handle answered writes, dispatches or a session change; none applied; its text says which (added 2026-12-25) |
| `answer_over_limit` | limit | an answer over a server limit a correct sidecar can reach |
| `handle_refused` | limit | a Zig handle's writes or dispatches over a limit |
| `page_too_large` | limit | a Zig render's page over a response |
| `worker_result_too_large` | limit | a worker's result over `worker_result_max` |
| `worker_queries_too_many` | limit | a worker asked more than `worker_queries_max` queries |
| `worker_deadline` | limit | a worker's run passed its own timeout |
| `sidecar_limit` | limit | the sidecar answered with the failure flag, class `limit` (its SDK refused a limit at the call; the text names it), for a phase or a worker's run (added 2026-12-25, protocol 26) |
| `items_undeliverable` | limit | a render's list held a js or signals item, to a request that came without the page's script (a Datastar request, or a navigation of a page that is not the engine's: a form or a link with no script, another program), which cannot carry one; refused before the commit, nothing applied; a navigation's page says it needs its script (added 2026-12-23) |
| `answer_violation` | protocol | an answer that breaks the protocol (since protocol 26, a failure with no class among them) |
| `sidecar_call_unreadable` | protocol | the sidecar answered with the failure flag, class `call_unreadable` (its SDK could not read the CALL, and ran no handler), for a phase or a worker's run (added 2026-12-25, protocol 26) |
| `commit_failed` | infrastructure | a revocation or the log's marker not written |
| `no_room` | infrastructure | no room now (pending index, large response buffers) |
| `no_log` | infrastructure | a dispatch with no log to record it |
| `send_failed` | infrastructure | the CALL not sent |
| `sidecar_closed` | infrastructure | the sidecar's connection closed with the CALL unanswered |
| `time_limit` | infrastructure | no answer in time; the process killed |
| `worker_process_ended` | infrastructure | a worker's run cut off by its process ending |
| `worker_server_restarted` | infrastructure | a dispatch the log held unresolved at start, ended `no_answer` without its worker running (added 2026-12-17) |

A RESULT that names an operation that does not exist, or one the
worker's source does not name, is `answer_violation`, the run's
failure: no cause of its own was needed.

A failure the sidecar answered carries its class since protocol 26
(`protocol.FailureClass`): the record keeps it as the cause
(`Cause.of_class`; a throw keeps `sidecar_failed` and `worker_failed`),
so the slot header's format did not change. The failure text is the
text after the class byte, at most `failure_text_max`. The answer frame
a record keeps is read by the record's own `protocol_version`
(`failures_command.answer_decode`): a record of protocol 25 or before
has no class byte, and its first byte is its text's. A worker's failure
operation is told `ended: "threw"` for every class: the class is the
record's alone, so the log's format did not change either. No class
costs its process: a request process takes its next CALL, and a worker
process its next run; only a run the server stopped, or whose answer
broke the protocol, has its process replaced
(`server_workers.zig`, `runs_answered_take`).

## What is recorded

Every operation the server gives up on gets the one log line; these get
a record:

- A request answered with the failure page, and a stream's first render
  that fails (its client is told to ask again and shown nothing).
- A stream's re-render that fails.
- An operation a worker submitted (named or failure) that does not
  commit.
- A cron's run that fails, including one whose CALL never went out (its
  query failed, or the send failed).
- A worker's run that failed: one record per run.

Not recorded, each on purpose:

- A cron's run refused for room the server lacks now: not a failure.
  The cron runs again without counting a failure. Its line says so.
- A worker's end waiting for a pipeline slot or a request sidecar: it
  stays in the pending index and is submitted when one is free.
- A request answered without a slot (no sidecar ready, every slot
  stuck): it has no reference, its page none, and no record. In
  development its page says so (below).

## Workers

A worker talks to the outside, so it is never replayed; its record
explains. A run that threw, gave an answer the server refused, asked
too many queries, passed its deadline or lost its process leaves one
record, with its dispatch, its attempt, the cause, and, when it threw,
its text. A run has one attempt since 2026-12-17: no worker is run
again, so `attempt` is always 1 for a run (it counted the runs started,
up to three, before). A dispatch found unresolved at start leaves one
record of its own (`worker_server_restarted`). A run's record keeps no
frames: deferred below.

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
  second is written over it. Submitted operations, crons' runs and
  streams' re-renders are recorded the same way. A worker's run is not: it is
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

## Replay (built 2026-12-12)

`tiger-web replay [--call=<n>] <db or record file> [<reference>]` gives
a record's CALLs to the project's handlers as they are now, shows what
they print, and compares each answer with the recorded one, byte for
byte. A debugging tool first (the owner's notes: find the input, add a
log line or a breakpoint, run it again); a determinism check second.
The guide (`docs/guide/failures.md`, "Replay") says what it is and is
not as a user reads it.

- **It reproduces** route, prefetch, handle and render when they depend
  only on what they were given: the CALL holds all of it, the rows
  included, so replay opens no database. A module-level variable, the
  environment or a file a handler reads makes it differ; the clock,
  randomness, the outside and timers are refused in replay as live,
  by the same guard (`ambient.ts`). A record run against newer code is
  a regression check, not a reproduction. The verdict of a difference
  says which of the two it is, by the handlers' fingerprint (below).
- **One dispatch, two callers.** The function that turns a CALL into a
  RESULT (`sidecarDispatch` in `packages/ts/src/dispatch.ts`) was moved
  out of `sidecar.ts`; the live sidecar gives it the frames shared
  memory holds, replay those the record holds. So replay runs the path
  that answered, not a model of it. A failure's text and stack go to a
  report function: the live sidecar logs a line, replay prints the
  whole stack.
- **Where it lives.** A command of the project's server
  (`src/replay_command.zig`), and a small entry of the SDK
  (`packages/ts/src/bin/tigerweb-replay.ts`, `replay.ts`). The server
  already reads the record (`failures`), decodes the CALL, knows the
  project's registry and which operations are native, and is what the
  CLI passes `failures` to; replay reuses all of it, and the answers'
  decoding and comparison are written once, in Zig, where `failures`
  uses them too (it now shows an answer decoded). The SDK's part only
  loads the handlers and answers frames. The other shapes cost more:
  replay in TypeScript alone would read the record's format a second
  time, in a second language, with its checksum; replay through a
  running server would need shared memory, a slot and a sidecar, and
  could not run beside `dev`.
- **How the record reaches node.** Two pipes. The server starts the
  handlers' command (`--handlers`, run by `sh -c` from the current
  directory; the CLI gives the TypeScript SDK's) with the CALLs on its
  standard input and the answers on a descriptor of their own, named by
  `TIGER_WEB_REPLAY_FD`, each frame `[len: u32 LE][frame]`, a READY
  first. Its standard output and error are the terminal's, so what a
  handler prints appears between replay's own lines, and a debugger's
  prompt is not swallowed. No shared memory, no socket, no file:
  pipes are what a parent and its child already have. The process is
  started by `node`, not `npx`, so `NODE_OPTIONS=--inspect-brk` reaches
  it and nothing else; nothing bounds how long a handler takes, as a
  debugger may hold it.
- **What is checked before anything runs**, each refused with its
  reason and exit code 2: no record of the reference (or of
  `--call`); a worker's run (never replayed); a record of another
  protocol version or registry checksum; an operation whose handler
  is native Zig (it sends no CALL); a record without frames (inputs not
  kept, or no CALL sent); frames that do not match their checksum; a
  CALL no sidecar answers. The READY is then checked: the handlers'
  protocol version, and the registry they were loaded with, which must
  be the record's (a project edited and not built again).
- **The verdict.** `same` for an identical answer; for a record of a
  failure, whether it fails again with the same text, or answers as it
  did with the failure in the server after it (a write SQLite refused:
  replay runs no SQL). On a difference the two answers are decoded and
  compared by part: status, session, each write (its SQL and
  parameters), each dispatch, the page from its first differing line
  and column, or the byte where they differ when no decoded part does.
  A record of a CALL that failed holds no answer: what the handlers
  answer now is shown, and the exit is 1.
- **Exit code.** 0 when every CALL gave its recorded answer, 1 when one
  did not or had none to compare with, 2 when refused or the handlers'
  process could not answer. Tests and scripts rely on it.
- **Export.** `tiger-web failures --export=<file> <db> <reference>`
  copies the reference's records (or `--call`'s one) to a new file in
  the record's own format: a file header and a slot per record, each
  copied verbatim with its checksums but for its sequence, which is
  renumbered so no two land in one slot. `replay` and `failures` read
  it as the database's file, and a file of one reference needs no
  reference given. No new format: what the refusals need (protocol
  version, registry, operation, call number, kind) and a checksum are
  the slot header's already, and the record's fuzzer and readers cover
  it; a round-trip unit test covers the copy. The file is sparse: 520
  KiB logical, a few KiB of disk. `--raw` stays what it was, one
  trip's bare bytes for a tool of one's own: nothing to check them by,
  nothing to say what they were recorded with, so replay does not read
  it.
- **Tests.** `packages/ts/test/replay_test.ts` (the shared dispatch
  gives the same bytes from either caller; a module counter differs; a
  throw's stack; the bin over its pipes) and the end-to-end test in
  `src/project_tests.zig` ("a recorded call is replayed, compared, and
  applies nothing"): a success, a dispatch, both trips of a two-trip
  request, a throw with its stack, a module counter replayed as
  `different` with its page decoded (it fails when the comparison is
  skipped: checked by planting that), the refusals a project can make
  (unknown reference, absent call, a worker's run, a damaged export,
  a registry changed by a new operation), an export replayed, and the
  database, its log and the worker's runs unchanged. Native Zig and
  protocol refusals are unit tests of `replay_command.zig`: no
  TypeScript project has a Zig handler, and no server records another
  protocol.

## Replay of every record (built 2026-12-12)

`tiger-web replay --all <db or record file>` replays every record that
can be replayed, oldest first, and fails if any answer differs from the
recorded one. The determinism of handlers is otherwise enforced only
where a source can be blocked: the build's check and the sidecar's
guard (`decision-handler-determinism.md`). State kept at the top of a
module, a file read and the environment are found only when a call is
given again. TigerBeetle's simulator compares on every run; the closest
we have is this, run at the end of a project's test run or a `dev`
session, over every call `--failures-calls` kept.

- **A process for each CALL, not one for all.** The question asked is
  whether an answer depends only on its CALL. One process given the
  calls in recorded order would replay the history the live sidecar
  saw: `dev` runs one sidecar process, and unless it was restarted or
  reloaded between them, a module-level counter is at 1 for the first
  call and 2 for the second in replay as it was live, so the check
  passes the handler it exists to catch. One process per operation has
  the same flaw within the operation. A fresh process gives every CALL
  the state of a module just loaded: any answer that read what an
  earlier call left differs, and a handler that only fills a cache it
  answers the same from passes, rightly. A record of two trips is two
  CALLs, each alone: the second trip's CALL holds everything it needs
  (the single replay's `--call=2` already relies on it).
- **The cost, and the processes at once.** Starting the handlers'
  process (node, the TypeScript loader, the modules) takes about 350 ms
  against well under a millisecond to answer. Measured 2026-12-12 with
  the example's 29 handlers, Node 22, 28 cores: 350 ms a CALL one
  after another, 132 ms with 4 started at once, 86 ms with 8; each
  holds about 180 MB while it loads. `all_processes_max` is 4: a full
  development ring of 4,096 calls in about 9 minutes and 720 MB, beside
  `dev` and an editor. A batch's processes start together and are then
  given their CALLs in recorded order, so the output does not depend on
  the number. A test run's few hundred calls take under a minute.
- **The handlers' output is held back.** With a process per CALL, every
  line a module prints at load, and the stack of every recorded throw
  that throws again the same, would print once per CALL and bury the
  differences. A difference names its reference; the single replay of
  it shows the output, the stack and the debugger.
- **Skipped, not refused.** A record that cannot be replayed is counted
  under its reason (`Unreplayable` in `src/replay_command.zig`, the
  single replay's refusals as an enum): a worker's run, a native Zig
  handler's, no CALL sent (a request before the sidecar was ready),
  inputs not kept, frames damaged, a CALL no sidecar answers, and two
  of its own: a CALL that failed with no answer (a timeout, a process
  that ended: nothing to compare with; the single replay shows what
  the handlers answer now), and a record written over while read.
  Records of another registry or protocol version are skipped too, not
  refused: mixed files are possible. The file's header holds neither
  (only the format and slot count), and `dev`, given a new operation,
  builds the server again and keeps the file, so one file holds records
  of two registries. The handlers' READY must still be of this
  server's registry: a project edited and not built again refuses the
  run.
- **The output.** Quiet for the same ones. For each CALL that differs,
  a line naming it (reference, CALL number, operation, when recorded)
  and the decoded difference as the single replay prints it, or that
  the handlers' process ended without answering, with how it ended, or
  that it did not answer in time.
  The first 16 are shown (`all_differences_shown_max`, its reasoning
  beside it: one stateful handler makes most of its operation's calls
  differ, so past a few the list repeats one cause), the rest counted.
  Then `replayed N: S same, D different; skipped K`, a line per reason
  skipped, and, on a difference, the two explanations and how to see
  one alone.
- **Exit code**, as the single replay's: 0 when every replayed CALL
  gave its recorded answer, 1 when one did not, 2 when refused (a
  reference or `--call` given, the handlers' process could not start
  or was not ready) or when nothing could be replayed: a check that
  checked nothing is not a pass.
- **Bounded.** One pass over the file's slots (the ring's size, at most
  16,384), at most `all_processes_max` records' frames and processes in
  memory at a time, an arena reset per CALL.
- **A time limit for each CALL** (`all_call_timeout_ms`, 10 s, its
  reasoning beside it). From its turn, a CALL's process has that long
  to give its READY and then its answer: the 5 s a request's CALL is
  given live (`sidecar_response_timeout_ms`), and 5 s more because the
  process is started for the CALL (about 350 ms alone, more with four
  loading at once on a busy machine). Live, a handler that loops was
  timed out and its record holds no answer, so it is skipped; one past
  the limit here loops or waits only in replay, which is what the check
  looks for. Its process is killed, with everything it started: under
  `--all` each handlers' process leads a process group of its own, and
  the group is sent SIGKILL when the process ends, whether it answered
  or not (an answered process that did not end would hold the wait).
  The group is then waited for whole, not its leader alone: the leader
  is `sh` (dash forks the command it is given `-c`, it does not exec
  it), and `node` is its child. Killed together, `sh` ends at once and
  `node`, its heap and threads torn down, after; replay waited for `sh`
  alone and returned while `node` was still ending, in the project's
  directory, where the test's `/proc` check found it now and then on a
  loaded machine (3 runs in 12 with six busy loops beside it). Replay
  is made the reaper of its handlers' orphans (`PR_SET_CHILD_SUBREAPER`)
  and waits for every process of the group (`waitpid(-group)`) until it
  has none left: when it returns, nothing it started is ending. Linux
  only; elsewhere a command that execs `node` leaves none.
  The CALL is said as a difference (`no answer in 10 s: its process was
  killed`), counted with them, and the run goes on: the exit is 1. A
  READY not given in time refuses the run, as a process that ends
  before it does. The waits are `poll` on the pipes, the input
  non-blocking (a CALL can be larger than a pipe holds). The single
  replay has no limit and stays in the terminal's process group: a
  debugger may hold it, and Ctrl-C reaches it.
- **What it does not prove.** Only the calls that were recorded, so
  only the paths the test run or session took; a handler can depend on
  module state on a path never recorded. A handler edited since gives
  `different` for a reason that is not a fault: the difference is
  counted apart, as with handlers changed since (below). And a CALL whose live answer happened
  to be the one a fresh module gives (the first call after a start) is
  not a witness: the counter's first call passes. The file and the
  environment are those of the replay, not the live run: the check
  finds a read of them only when they changed in between.
- **Found while building it: replay beside `dev` killed its sidecar.**
  The CLI writes the SDK's files into `node_modules` before every
  `replay` (`ensure_package` in `cli.zig`), and wrote them in place:
  the native addon, which the running sidecar has mapped, was truncated
  and written again under the mapping, and the sidecar died; `dev`'s
  next request found it gone (the counter's second call answered
  `seen=1` live). Each file is now written to a file of its own and
  renamed over the old one (`Dir.atomicFile`), which leaves the mapped
  file whole. The single replay had the same fault; its test ran after
  stopping `dev`.
- **Tests.** `src/project_tests.zig`, "replay --all gives every
  recorded call again, each alone": a session (a write, two trips, a
  dispatch, a throw, a worker that throws, the counter once) replays
  all the same, beside the running server, its worker's run skipped
  and counted, the handlers' output held back (exit 0); the counter's
  second call makes `--all` exit 1 naming that CALL with its page
  decoded; a handler whose second trip loops unless its first ran in
  the same process (a flag at the top of its module) is said as not
  answering in 10 s, the other calls replayed, exit 1, the run ended
  within the test's own limit (120 s) and no process left in the
  project's directory (`/proc`); without the limit the test fails at
  its own (checked by planting it). A handlers' process is node and the
  esbuild service tsx starts, both in its group; with the kill and the
  wait planted away, the `/proc` check names both. That the group is
  waited for whole is a unit test of `replay_command.zig` (a command
  whose `sh` forks a child that does not end: after the end a signal 0
  to the group finds none; without `group_reap` it fails every run). esbuild ends by
  itself when node's pipe closes, so a kill of node alone also leaves
  nothing today; the group is killed so that nothing a handler or a
  loader starts depends on that. An export replays the same way; a
  reference with `--all` is refused. With the comparison forced to `same`, the test fails
  (checked by planting it). The skip reasons a scaffolded project
  cannot make (native Zig, protocol) are the single replay's unit
  tests, on the same `refusal`.

## The handlers' fingerprint (built 2026-12-12, protocol 14)

Replay runs the handlers as they are now. When an answer differs it
needs to say whether the code changed since the record, or a handler
depends on something it was not given. TigerBeetle names the code that
made a state by the release in every message header
(`vsr/message_header.zig`, `release`); a record here names the code
that answered its CALL.

- **The sidecar hashes what it loads, and says so in READY.** Once at
  start, before READY, it takes a 128-bit hash of its code
  (`packages/ts/src/fingerprint.ts`): the generated registry and every
  file of the project a relative import reaches from it (read from
  the text, so the same files on every machine, whatever loaded first),
  the project's lockfiles (they stand for `node_modules`, which is
  never walked), and every `.ts` file of the SDK's own source (its
  version is always 0.1.0). Paths relative to their root, sorted, each
  file framed by its path's length, its path, its length and its
  bytes, each part by a tag and a count; SHA-256, the first 16 bytes. No
  absolute path and no time is in it. Not the scanner's hash in the
  built server, considered first: `dev` reloads an edited handler
  without compiling the server again, so a hash built into the server
  goes stale where replay is used most.
- **What it misses**, so a difference with "the same code" can still
  be a change: an import whose path is computed or not relative (a
  `tsconfig` alias, the package's own name), a file outside the
  project's directory, a package changed in `node_modules` with no
  lockfile change, Node and tsx themselves. A file the handlers read at
  run time and the environment are not in it on purpose: they are what
  a difference with the same code points to. An import inside a
  comment adds a file, never drops one.
- **Bounded and cheap.** At most `fingerprint_files_max` files (4,096)
  and `fingerprint_bytes_max` bytes (64 MiB), each with its reasoning
  beside it; past them the sidecar does not start. Measured 2026-12-12,
  Node 22: the example (a registry and 29 handlers, 128 KiB; a 17 KiB
  lockfile; the SDK's 27 files, 207 KiB) in 2 ms at start. The sidecar
  says it on start (`[shm] handlers <12 hex digits> (fingerprint in N
  ms)`).
- **READY carries it** (31 bytes, protocol 14). The server keeps it per
  channel beside the process id (`SidecarChannel.handlers_fingerprint`),
  so several processes, a restart and each of `dev`'s reloads state
  their own, and never refuses on it. A record of a CALL copies its
  channel's into the slot header, from its padding; a record of a
  channel that closed keeps it, the channel's value being cleared only
  after the slots it held are recorded. A record with no CALL answered
  by a sidecar (a native handler's, one given up on before a sidecar
  was chosen or before its CALL was sent, a worker's run) holds 0,
  unknown. Format version 3: a file of version 2 is moved aside.
- **Replay states its own** in its READY, hashed the same way from the
  same directory, and compares: the same, `the handlers are the ones
  recorded: a handler depends on something it was not given`; another,
  `the handlers have changed since this was recorded`; either 0,
  unknown, and both reasons are said. It never refuses for a different
  fingerprint: a record run against newer code is a regression check.
  The single replay shows both, short (`handlers  9f3a51c0e2d4
  recorded, 9f3a51c0e2d4 now (the same)`); `--all` says it under each
  difference and splits the count (`N different (S with the handlers
  recorded, C with handlers changed since[, U unknown])`), still exiting
  1 on any difference. `tiger-web failures` shows it in a record's full
  view.
- **Tests.** `packages/ts/test/fingerprint_test.ts` (the same files
  give the same value in another directory; a changed byte in a
  handler or a file it imports, a renamed file, a changed, added or
  removed lockfile, a changed SDK file each change it; a file nothing
  imports and one in `node_modules` do not; the order found does not;
  the framing; a vector computed apart, in Python; the bounds). Sim
  (`sim_sidecar_calls.zig`, `sim_sidecar_failures.zig`): two
  processes' records each name their own, a process restarted with new
  code names that, and a CALL cut off by its process's close names the
  process's code. End to end (`src/project_tests_fingerprint.zig`): the
  module counter replays as the same code with a different answer;
  after its handler is edited under `dev`, its older record replays as
  changed code, and `--all` counts both as changed.

## A CALL as text (built 2026-12-12)

`tiger-web failures --export=<file>.json <db> <reference> [--call=<n>]`
writes one recorded CALL as JSON; `tiger-web replay <file>.json` reads
it, encodes it and gives it to the handlers. The owner's goal: a CALL a
developer can read, edit and run (`src/call_text.zig`; the user's view
is `docs/guide/failures.md`, "Editing a request and running it").

- **Command shapes.** Two flags already meant "a record to a file" and
  "a file to the handlers": `--export` and `replay <file>`. The text is
  picked by the name's `.json`, so there is no third command, no flag
  to forget, and a record file and a text cannot be confused (a text
  names one CALL, so `--call` is needed when the reference has several,
  and `replay` refuses a reference, `--call` or `--all` beside one).
- **One encoder, in Zig.** The text is read by the server binary, which
  knows the project's operations, its body limits and its prefetch
  keys, and encodes the frame with the builders it sends CALLs with:
  `HandleRenderType.build_frame`, `build_route_prefetch_args`, taken
  out of `server.zig` for it, and `build_submitted_prefetch_args`
  (`build_worker_completion_frame` until 2026-12-17). The
  frame then goes through the replay path that exists
  (`replay_command.run_text`): the same pipes, the SDK's
  `sidecarDispatch` and its guard. No CALL is written in TypeScript, no
  second wire format exists, and there is no entry per phase.
- **The rows' keys.** A handle_render's row sets are positional on the
  wire; the SDK names them by the scanner's prefetch keys. The server
  had no such table, so the scanner now emits one
  (`prefetch_keys` in `project.generated.zig`), checked at compile time
  against `prefetch_specs` where both exist (`prefetch_keys_check`).
  The text names each row set by its key, and refuses a frame or a text
  whose row sets are not its operation's keys in order.
- **The round trip.** `export_text` encodes its own text again and
  asserts it is the CALL's bytes, so every export checks it. Tested: a
  unit test per kind with every cell type; the sim harness exports
  every CALL its records keep at the end of each test
  (`sim_sidecar_harness.zig`, `calls_as_text_check`: route_prefetch,
  handle_render and submitted_prefetch; it skips the two-trip CALLs
  whose simulated declarations are not the operation's keys); the
  end-to-end test exports every CALL of a session; `call_text_fuzz.zig`
  (a fuzzer of its own, in `tiger-fuzz`, on a test project of every
  role, as no operation of the shop sends a CALL) makes random CALLs,
  damaged frames and damaged texts.
- **Outside input.** Every limit the server holds its own CALLs to is
  checked, with a message that names the field and the limit: the body
  (`request_body_max` for a request's own bytes, `body_max` for a body
  `route` returned, a cron's or a submitted operation's),
  the path (`http.max_header_size`), the parameters (one list per
  query, `parameters_max`, `handle_render_params_max`), the columns
  (`columns_max`, `column_name_max`), a cell (`cell_value_max`), the
  room for rows (`rows_max`), and the context's rules (a time of 1 to
  2^53, no user without a visitor, a seed not all zeros). An operation
  of another build, root, a native one, a kind its role is not given
  (a worker's operation never: it runs in a worker process; a cron's
  run with no request and no browser; a submitted operation with no
  visitor, by `submitted_prefetch` or a `handle_render` with no route;
  a request with a visitor), a field that does not
  belong and a field given twice are refused. A text is at most
  `text_size_max` (16 frames, with its reasoning).
- **Exit.** 0 when the handlers answered (success, a route declined, a
  reroute), 1 when they refused (a throw, or the SDK's limits), 2 when
  the file is refused or the handlers' process could not answer.
  Nothing is compared: an edited CALL has no recorded answer. (Until
  2026-12-26; since, a text carries its answer: below.)
- **The answer in the text (2026-12-26, text version 3; piece 16,
  rulings 3 to 5, `docs/plans/syntax-audit.md`).** An export writes the
  record's answer beside its CALL, `"answer": {"handlers", "hex"}`: the
  RESULT frame whole, as hex, and the fingerprint of the handlers that
  gave it (`null` when the record does not say). Replay of a text that
  carries one compares the answer now with it, byte for byte, with a
  record's verdicts and exit codes (0 same, 1 different, 2 refused), and
  says from the fingerprint whether the handlers changed since; a text
  with none is run and shown as before, with the exit codes above.
  Version 2 texts still read: the same shape, with no answer.
  - *Why the RESULT's bytes, not a decoded form.* Replay compares bytes,
    and a record keeps an answer as it came, the server's refusal of it
    included: only the bytes say every answer exactly, and say it once.
    A readable form beside them would be a second copy to keep in step,
    and an edit to it would change nothing. Replay and `failures` show
    the answer decoded.
  - *What is checked.* At least a RESULT's prefix, at most a frame, the
    RESULT tag, and the CALL's request id (the server takes no answer of
    another): a text whose `request_id` was edited is refused, naming
    both numbers, and an export refuses a record whose answer is not its
    CALL's, so that every text it writes reads back. `text_size_max`
    grows by the answer's hex, 2 frames.
  - *Round trip.* `export_text` asserts the answer reads back too; the
    fuzzer gives two CALLs in three an answer (some a frame's worth);
    the sim harness exports every recorded CALL again with its answer,
    and stops on a refusal.
- **A folder (2026-12-26, ruling 5).** `replay <folder>` reads every
  file named `*.json` in it (not a folder inside it; a link to a file is
  followed), in the order of their names' bytes, at most
  `folder_texts_max` (4,096). Every text is checked before any runs: one
  refused refuses the run (2), naming each, because a folder kept as
  tests must not pass over a broken case. Then each text that carries an
  answer gets a handlers' process of its own, as `--all` gives each
  record, for `--all`'s reason (an answer must depend on its CALL alone;
  a case passes or fails whatever the folder's order), four at once,
  output held back, 10 s each: a line per text, then the counts. A text
  with no answer is not run and changes no verdict. Exit 1 when one
  differs or is late; else 2 when none carries an answer; else 0. No
  test language of its own, as ruled: the folder is the suite.
  - *Not built:* writing an answer back (a case whose handler now
    rightly answers otherwise is exported again from a new record), and
    `--export-text` and `--raw`'s removal (rulings 1 and 2), each its own
    change. Ruling 6 is a line of the export's output: the file holds the
    request's data, and nothing is removed from it.
- **What the JSON cannot carry**, refused, never dropped: bytes after a
  CALL's args; a row set of rows with no columns (no query returns one,
  and its text would have no frame bytes behind it); row sets that are
  not the operation's keys (a two-trip CALL whose sidecar declared other
  queries: never the SDK). Everything else is said exactly: a byte
  string that is not UTF-8 as hex, a NaN by its bits, an infinity by
  name, a real by its shortest digits that read back as its bits, a
  body as JSON only when JSON written compact gives its bytes again.

## How long a CALL took (built 2026-12-12, format version 4)

The owner's notes: "use the tick to track: failures, time the function
took". Every record says how long its CALL took
(`failure_record.Duration`): `call_ticks`, and `call_tick_ms`, the
length of a tick when it was recorded, so a reader needs no constant of
the server's; `call_tick_ms` is 0 when nothing was timed. Both come
from the slot header's padding.

- **What it measures.** From the tick the CALL was sent in to the tick
  its answer arrived in (`Failures.call_answered`, at the one place a
  RESULT is taken, `shm_on_frame`), or to the tick the server gave up
  on it unanswered: the time limit (`Failures.time_limit_pass` stores
  the limit as it passes, so a timeout records exactly 500 ticks
  however late the close comes), or the close of a sidecar's
  connection. That is the sidecar process's answer as the server saw
  it: the trip through shared memory, the wait until the process picks
  the CALL up, the handlers' phases, and whatever else that process did
  meanwhile. Not the handler's CPU time, and not the operation's time
  in the server: its queries, its commit, a wait for the mutation turn
  or a slot are outside it. A request of two trips has a record per
  CALL, each timed alone, as `pending_since` restarts at each CALL.
- **Which records.** Every CALL a slot sent (`call_number` above 0)
  and every worker's run, and nothing else: the writer asserts it. A
  run is timed from `Entry.dispatched_tick` to `Entry.answered_tick`
  (set by `poll_completions` when its RESULT or its last query arrived,
  not when its end was taken), or to
  its deadline or its process's end.
- **Ticks, not the monotonic clock.** The tick is the server's unit of
  time and the one its limits count in; it is the same under the
  simulator as in production (the simulator's monotonic clock is ticks
  too), so a seed gives the same records; and it costs no clock read:
  the tick a CALL was sent in was kept already (`pending_since`, for
  the response timeout). The price is resolution: 10 ms, read as
  `under 10 ms` or `about N ms (N ticks)`, each give or take a tick. A
  handler's ordinary millisecond is under a tick; what the duration is
  for is the slow call and the timeout. A finer measure would be a
  clock read on every CALL and answer, for a figure the record's reader
  cannot act on more than this one.
- **Shown** in `tiger-web failures`'s list (the last column) and full
  view (`call took`), and on the development page. Tests: a CALL
  answered after 0, 1, 7 and 120 ticks records each, as a failure and as
  a call record; a timeout records the limit; a worker's deadline its
  timeout (`sim_sidecar_failures.zig`); the fuzzer writes and reads it
  back (`failure_record_fuzz.zig`).

## The record on the page, in development (built 2026-12-12)

The owner's notes: "In dev mode record inputs and outputs and show them
to the user for them to debug easily". With `--failures-on-page`, which
`tiger-web dev` passes, the failure page shows the failure's record
under its plain message (`failure_page.write_development`): the
operation, the stage, the cause and its kind, what was applied, how
long the CALL took, the sidecar's error text, and the two commands to
run next, `tiger-web failures <db> <reference>` and `tiger-web replay
<db> <reference>`, with the database as the server was given it and
the reference filled in. Both forms: before `</body>` in a navigation's
document, inside the notice of a Datastar event.

- **Its own flag, not `--failures-calls`.** `--failures-calls` is about
  what the file keeps; the guide tells a test run to pass it too, and
  an operator may keep every call on a staging server for `replay
  --all`. Neither should put handlers' error text in front of whoever
  loads a page. A flag named for what it does, that nothing implies, is
  the explicit choice: a production operator would have had to type
  `--failures-on-page` on the server's command line. It is refused with
  `--failures=0`, as the other record flags are, and said at start.
- **Why production stays silent.** The teapot decision: the page tells
  the reader what is known about the outcome, and the why is the
  developer's. A handler's error text is whatever its code put there (a
  row, a key, a user's input), and the reader of a production page is
  anyone. Production pages are byte for byte what they were (a golden
  in `failure_page.zig`, and a sim test that compares every form with
  `failure_page.write` with every input kept).
- **Where the record comes from.** `cancel_slot` records a failure,
  then answers: `Failures.slot_failed` keeps the request's record
  (`failure_page.Development.shown_set`, its text copied) and
  `Failures.page_write` writes the page from it, asserting the
  reference is the page's. The page says when the record was not kept
  (dropped past the per-tick bound, a write that failed, no file) and
  then gives no commands; and when replay will refuse (no CALL sent, no
  inputs kept). A request answered before it held a slot has no record:
  the page says so.
- **Escaped, one line.** Every value is escaped (the five characters
  `html.escaped` escapes, and a line break as `&#10;` or `&#13;`), so
  the section is one line: a Datastar data line cannot be ended by an
  error text, nor can it add an event. The database path is one word
  for the shell (single quotes when it needs them, a `'` as `'\''`,
  `./` before a leading `-`), then escaped.
- **Bounded.** In the connection's own 64 KiB send buffer, as the
  production page. The section is at most 44,183 bytes
  (`section_size_max`, its sum beside it): its words (2,048), four names
  (`name_max`, 128, each byte at most 6 escaped), the error text
  (`protocol.failure_text_max`, 1,024 bytes, at most 6,144 escaped), a
  duration, a log entry's number, and two commands whose path is at
  most `db_path_max` (1,024 bytes; `--failures-on-page` with a longer
  `--db` is refused) at 16 bytes a byte (`'` is `'\''` and each `'`
  `&#39;`). With the longest production page and cookie, under 46 KiB.
  A unit test writes the worst case. A stream's request never gets the
  page (it is told to ask again), so the stream page limit does not
  apply.
- **A click in the record does not close the Datastar notice**
  (`event.stopPropagation()`), so the commands can be selected.
- **Tests.** Unit (`failure_page.zig`): both forms, the hostile text,
  no slot, every reason a record is not kept or not replayable, the
  shell word, the worst case, the production golden. Sim
  (`sim_sidecar_failures.zig`): both forms through the server with a
  hostile text (HTML and a Datastar event's terminator), the no-slot
  page, production unchanged byte for byte. End to end
  (`src/project_tests_failure_page.zig`): under `dev` a handler that
  throws gives a page with its text and the commands, and the two
  commands, read back from the page's HTML and run by the shell as
  they stand, show the record and replay the failure.

## Reading it: `tiger-web failures`

`tiger-web failures <db> [<reference>] [--raw]` lists the records newest
first, or shows one in full by its reference or a prefix of at least 8
of its digits, with the CALL and its answer decoded. `--raw` writes the
frames' bytes; `--export` copies the records to a file of their own
(above, "Replay").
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
- **Replaying one phase** (the owner's "cli repl", developer-primitives
  phase 3). Edited inputs are built (above, "A CALL as text"); a phase
  alone needs an entry per phase and inputs the server never built, a
  second dispatch beside the one shared. Starts as that phase item, on
  the same dispatch.
- **Generated inputs** for a CALL as text: a body made from its type
  needs the body types, which are parked (the adapters own them). The
  text takes the body a developer writes.
- **A persistent interactive prompt.** Each `replay <file>.json` starts
  the handlers' process and runs one CALL: an editor and the command
  line already give the loop, and a prompt would hold handlers loaded
  across edits, which replay exists to avoid.
- **Replaying a sequence by seed** (the simulator, phase 4). One
  record is one call; a sequence needs the application's handlers
  under the framework's simulation, which is its own design.
- **The request's raw HTTP bytes.** The record holds the CALL, what
  the handlers were given; the HTTP layer is the framework's and
  tested by its own fuzzers. Keeping the bytes is a second copy of up
  to the receive buffer per record, and replaying them needs a
  server. Starts if a bug is found that the CALL does not show.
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
  finds the record, and replay and an export name it so. Starts if a
  record must be named apart from its request.
- **Keeping the first failures of a storm** apart from the ring. Starts
  if a storm is seen to overwrite its own cause.
- **Refusing module-level state in a handler at build**: the largest
  hole in replay; reads source, per language.
