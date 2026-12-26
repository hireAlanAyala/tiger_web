# Decision: crons, scheduled operations

Owner, 2026-12-10, after two design reviews. Built the same day. For
users: `docs/guide/cron.md`.

## What a cron is

An operation the server runs on a schedule instead of for a request. Its
prefetch is run by the server, its handle by the sidecar, and its writes
and dispatches commit in one transaction with an ordinary log entry, as
any mutation's. It has no route, no render and no client.

```ts
// [cron] .purge_login_codes
// every 1m
// [prefetch] .purge_login_codes ...
// [handle] .purge_login_codes ...
```

The precedent is TigerBeetle's own scheduled operation, `pulse`
(`src/vsr/replica.zig`, `on_pulse_timeout`; `src/state_machine.zig`,
`pulse_needed`): when pending transfers are due to expire, the primary
injects a `pulse` request into its own pipeline. It is prepared,
committed and replicated like any operation; nothing about it lives
outside the log. A cron is the same idea: a scheduled run is an
ordinary logged operation, with nothing of the schedule kept anywhere
else.

## The design as built, and why

### The developer's side

- **Syntax.** `// [cron] .name`, then `// every <N><unit>` (s, m, h;
  1 s to 24 h), then the operation's `[prefetch]` and `[handle]` in the
  same file. A `[cron]` annotates no function of its own: in the
  scanner it is an annotation whose body is the `every` directive and
  which must be followed by the next annotation (code, a comment or the
  end of the file after it is refused). After a `[cron]`, any
  `// every ...` is the directive, so a mistyped one is refused, not
  skipped; after any other annotation only `every` and one word is, so
  a comment that begins with "every" stays a comment. The interval is
  carried on the `Annotation` (`every_ms`), and the cron is registered
  even when its directive was refused, so that its other phases are
  checked as a cron's.
- **What the prefetch may read.** The server runs a cron's prefetch,
  always: there is no request for the sidecar to route and no second
  kind of CALL to declare a cron's queries. So every parameter must be
  one the server has with no request: `msg.now` exactly, or a number.
  Anything else is a build error that says to do the arithmetic in SQL.
  One path for crons, and no new frame.
- **Mutation or read** is derived as for a request
  (`handle_may_write`). A cron that neither writes nor dispatches is
  allowed, and does nothing visible.
- **At most 16** (`protocol.crons_max`): the schedule is a fixed table,
  and with one run at a time 16 due together means the last waits for
  15 others.
- **Status and session action.** The status is only logged. The
  session action is read from the answer and dropped, as that of an
  operation a worker submitted is: both have no connection, so no
  cookie is written
  (`commit_render_sidecar`, the branch with no connection).
- **TypeScript only.** A `[cron]` in a Zig file is refused by the build.

### The schedule (`src/framework/cron.zig`)

A pure state machine: no IO, no clock, no project types. It is given
each cron's interval in ticks at init and the server's tick at every
call; the server asks it which cron to run (`next`), says when one
starts (`start`) and how it ended (`finish`).

- **Every cron is due at start**, and none runs before a sidecar is
  ready. Nothing is persisted: after a restart every cron is due again.
- **One run at a time**, server wide. Among the crons due, the one due
  longest runs first; ties go by table order (operation value). So
  crons hold at most one pipeline slot, a burst at start is spread out,
  and the order is deterministic.
- **The interval counts from the end of a run** to the start of the
  next. A cron slower than its interval is then never due for ever.
  Missed intervals are never made up.
- **How a run ended sets the wait:** applied, the interval, and the
  failures in a row back to zero; failed, the interval doubled once per
  failure after the first, up to the larger of the interval and five
  minutes (`protocol.cron_backoff_max_ms`, with its reasoning: a
  1-second cron whose handler overruns the 5-second limit would
  otherwise get its sidecar killed every few seconds, taking other
  requests' work with it); refused for room, the interval, the count
  unchanged.

### The server's side (`src/framework/server.zig`)

- **Where a run is tried.** In `resume_mutation_waiter`, after the
  operations for workers' ends (`submitted_start`; worker completions
  until 2026-12-17) and before the requests that wait for the turn, and
  in `poll_sidecar`, after them. They go first because they free places
  for workers; crons go before waiting requests because a
  cron that writes would otherwise wait as long as requests keep
  coming. Conditions, all required, else the cron stays due and nothing
  is taken: a sidecar ready, no cron running, an idle slot, and for a
  cron that writes the mutation turn free.
- **Slot kinds are explicit.** `PipelineSlot.kind` is `request`,
  `submitted` (`worker_completion` until 2026-12-17), `cron` or
  `stream` (`none` when idle), set where the slot is taken. `invariants`
  pairs each with its field (a connection, the dispatch it resolves,
  the cron's index), checks at most one cron slot, and that it is the
  one the schedule says is running. The branches that read "no
  connection" as "a completion" now name the kind.
- **The run reuses the handle_render CALL with no route**, the frame
  the second half of two trips already sends: operation, an id of
  zeros, an empty body, the rows the server read, and the run's time.
  The sidecar knows from its generated table (`crons` in
  `handlers.generated.ts`) that the operation is a cron: it refuses a
  CALL with a route for one, and renders nothing. A route result naming
  a cron is a protocol violation (`parse_route_result`).
- **A refusal for room is told apart from a failure** by a new
  `CancelOutcome.no_room`, returned where the server lacks places for a
  run's dispatches (`dispatches_have_room`, `native_dispatches_refused`)
  or a large response buffer (`page_buffer_reserve`). A request is
  answered as before (nothing applied); a cron's run is ended `no_room`
  in `cancel_slot`, every other outcome `failed`. A run that dispatches
  while the server has no log to record it in (`CancelOutcome.no_log`,
  2026-12-11: `decision-wal-dispatch-crash.md`) ends `no_room` too: the
  server lacks what the run needs, not the cron, so it neither backs
  off nor counts as a failure; it is refused again at each interval
  until the server is restarted with a log it can write.
- **The answer** is read and checked as any handle answer, with the
  same limits (21 writes, 4 dispatches, 16 workers out).
- **No sidecar.** A server started without one runs no cron, and warns
  once at start with how many it has.
- **Logging.** Debug per run (cron, status, ticks it took); a warning
  per failure (failures in a row, the wait) and per refusal for room.

### Generated

The project file has `cron_intervals_ms`, one entry per operation
value, null for what is not a cron, as `worker_timeouts_ms` is. It is
the one statement of which operations are crons: `App.crons`,
`App.cron_intervals_ticks` and `App.is_cron` derive from it, and
`project.cron_intervals_check` asserts at comptime that only crons have
one, each in range and whole ticks, at most 16, none routed, and each
with a one-trip prefetch whose parameters are `now` or a number. The
manifest's cron entry carries `every_ms`.

## What the reviews changed

The first design (`docs/plans/cron.md`, deleted) kept a `last_run`
per cron and ran it when the interval had passed since. The two
reviews changed:

- **End to end, not start to start.** Counted from the start, a cron
  slower than its interval is due again the moment it ends, for ever.
- **One run at a time.** Several at once could take every slot and the
  mutation turn in turns, holding requests up; a burst at start would
  run them all together.
- **Backoff on failure.** Without it a failing cron retries every
  interval; a 1-second cron that times out gets its sidecar killed
  every few seconds.
- **A refusal for room is not a failure.** The server was full; the
  cron did nothing wrong, and backing it off would only delay work that
  is due.
- **The contract's wording.** "Runs every N" promised a timer. What is
  built promises a chance to run at least an interval after the last
  run ended, shortly after every start, not exactly once; what must
  happen at a time belongs in a table the cron queries.

## Where the reviews differed, and what was chosen

- **Ticks, not elapsed real time.** One review counted the interval in
  wall-clock time. Ticks were chosen: every other timeout of the server
  counts them, so there is one clock for all of them, and the
  simulation drives it. A tick that lags under load makes a run later,
  which "at least the interval apart" allows. Ticks wrap (`u32`); the
  schedule compares only ticks elapsed between calls, far below half
  the range.
- **The run's time** is the operation's like any other's
  (`decision-operation-time.md`): a run that writes has a `now_us` after
  every mutation's before it, and one that only reads has the clock's,
  which can be earlier than the last run's if the clock was set back.

## Deferred

Each is an open entry in `docs/plans/todo.md` ("Crons"):

- Per-cron statistics for the developer: last run, lateness, failures.
- ~~A cron's writes reaching open pages.~~ Done with live updates
  (2026-12-11, `decision-live-updates.md`): a run's writes commit like
  any other, and a live page that read a table they wrote is sent
  again.
- Native Zig crons (and with them crons in the state-machine fuzzer).
- Refusing `Date.now()` in a handler.
- A run is limited to what one handle may do (21 writes, 4 dispatches).

## Tests

- `cron.zig`: every rule above, without a server, including the wrap
  of the tick counter. `cron_fuzz.zig`: the schedule against a model
  that keeps absolute time in 64 bits.
- `sim_sidecar_cron.zig`: the rules through the server, with the
  example's cron and a second one the simulation's project adds
  (`list_items`, `sim_sidecar_project.zig`).
- `sidecar_answer_fuzz.zig`: a cron's answer, any bytes, is applied
  exactly or refused changing nothing.
- `project_tests.zig`: a real cron every second through the CLI's
  build, the real sidecar and a worker; the build's refusals.
