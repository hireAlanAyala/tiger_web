# Decision: a phase is not given the clock, randomness, the outside or waiting

2026-12-12. `packages/ts/src/ambient.ts`.

## Why

`route`, `prefetch`, `handle` and `render` must give the same answer
when run again on the same operation: a live page is rendered again,
and a recorded request is to be replayed
(`decision-failure-record.md`, `docs/plans/developer-primitives.md`).
The framework gives each phase what it needs for that: the operation's
time (`now`, `decision-operation-time.md`) and its randomness
(`random`, `decision-handler-random.md`). What was missing was a way to
make sure a handler uses them and nothing else.

TigerBeetle's state machine is never handed a clock or a source of
randomness, so it cannot reach one. A TypeScript handler cannot be
built that way: it runs in a shared runtime whose globals (`Date`,
`Math.random`, `fetch`, timers) are in reach of every function. So the
sidecar withholds them, for exactly as long as it is calling a phase.

## What it does

When the sidecar starts, before it loads any handler module, it replaces
each source with a wrapper (a `Proxy` over the original, so properties,
prototypes and `instanceof` are unchanged). A wrapper passes the call
through, except while a phase is being called, when it throws:

```
[handle] .create_order: uses `Date.now()`, which reads the machine's
clock: use `ctx.now`, the operation's time (at stampedAt (src/util.ts:4:10))
```

The words are the build's (`nondeterministic_message`), and the request
fails the way it fails when a handler throws. Because the wrappers are
in place before handler modules load, a reference a module takes at
load (`const now = Date.now`) is a wrapper too, and so is an ESM named
import of `node:crypto` (`syncBuiltinESMExports`). A helper is caught
wherever it lives. A handler that catches the error and goes on still
fails: the phase's first refusal is thrown again when the phase ends.
A failed `assert` is kept the same way (`phaseFail`, called by
`assert.ts`): the first failure of either kind is the one thrown. In a
worker, which runs in no phase, it is kept by the run (`runFail`,
`action.ts`).

Withheld: `Date.now()`, `new Date()` with no argument, `Date()`
(`new Date(x)`, `Date.parse` and `Date.UTC` keep working),
`performance.now()`, `process.hrtime()` and `.bigint()`, `Math.random()`,
the Web Crypto's `randomUUID` and `getRandomValues`, `node:crypto`'s
`randomBytes`, `randomInt`, `randomUUID`, `randomFillSync` and
`getRandomValues` (the last calls the Web Crypto's), `fetch`,
`setTimeout`, `setInterval`, `setImmediate`, `queueMicrotask`.
`createHmac` is not touched: `ctx.random` uses it.

Only the handler's call is inside the window (`phaseRun`). The
sidecar's own work, its timing included, runs outside it. A worker is
never run inside it: workers are async and reach the outside by
design. JavaScript runs one function to the end before any callback,
timer or promise continuation runs, and the sidecar calls a phase
synchronously from the native poll (`pollRequests` in
`packages/ts/native/shm.c` calls back into JavaScript with
`napi_call_function`, from a JavaScript turn of `ShmClient.startPolling`).
So no worker code can run while the flag is set.

Cost (measured 2026-12-12, Node 22, in a loop): running a phase through
`phaseRun` adds a few nanoseconds. A wrapped function costs about 11 ns
more per call outside a phase (`performance.now()` 25 to 36 ns), and
`new Date(x)` about 56 ns more (27 to 83 ns), because it goes through
the `Proxy`. A request through the sidecar takes tens of microseconds.

## The process is in UTC

`ambientInstall` also sets the process's time zone to UTC, over the
machine's and over a `TZ` in the environment. The three processes that
run a project's code call it before they load that code: the sidecar,
the worker process and replay. So a page that prints a local time prints
the same one on every machine and when replayed. It is set in the
process, not in the environment the server gives it, because a project's
`start` line is the project's and may set its own.

## The build's check stays

`nondeterminism_check` (`src/annotation_body_checks.zig`) refuses the same
forms in the annotated function's own body when the project is built.
That is the earlier error: it is shown before anything runs, with the
file and line. The run-time refusal covers what the build cannot read:
helpers, references taken at load, and globals reached another way.

## Refused: running each phase twice

Running every phase twice and comparing the answers was considered.
It passes a handler that happens to give the same answer twice (the
clock read twice in one millisecond, a cache filled by the first call),
and it doubles the work of every request.
Withholding the sources names the line that broke the rule, and costs
almost nothing.

## Each SDK does this its own way

What is withheld, and the wording of the refusal, is the framework's.
How it is withheld belongs to each language's runtime: another SDK may
hand its handlers a restricted environment, or check imports, as fits
the runtime. The TypeScript SDK wraps globals because that is what
Node allows.

SQL is a third way to the clock and to randomness, and is closed by the
database's side and not by an SDK: `decision-database.md`, "A handler's
SQL asks for no time and no randomness".

## Not caught

- State kept at the top of a module (a counter, a cache): a phase can
  read what an earlier one left. The largest hole for replay.
- Synchronous system calls: `fs.readFileSync`, `child_process.execSync`
  and the like.
- The environment: `process.env`, and the machine's locale
  (`toLocaleString`). Node reads the locale from the environment when it
  starts, so unlike the time zone it cannot be set from inside.
- Clocks reached another way: `Intl.DateTimeFormat().format()` with no
  date, `performance.mark()`, `process.uptime()`, an event's
  `timeStamp`.
- `process.nextTick`: Node's own streams call it when a handler writes
  to the console, so withholding it would break `console.log`. Like
  every wait, what it schedules runs after the phase has answered.
- `node:timers` and `timers/promises`: their callbacks also run after
  the phase.
- A handler that sets out to get around it: `node:vm`,
  `process.binding`, a reference taken before the sidecar started
  (only possible for a sidecar handed its handlers by a road other
  than its own bin, `createSidecar` called directly).

## The check for what the guard cannot block: `replay --all`

What is not caught above is found when a call is given again:
`tiger-web replay --all` (`decision-failure-record.md`, "Replay of
every record") gives every call `dev` or a test run recorded to the
handlers as they are now, each in a fresh process, and fails if any
answer is not the recorded one, byte for byte. A fresh process per call
is what makes it catch module-level state: given the calls in their
recorded order in one process, a counter would count as it did live and
pass. It is a check after the fact, not a guard: it names the call
whose answer differed, not the line that read what it was not given
(the single replay of that call shows the handler's output and takes a
debugger).

What it still does not prove:

- Only the calls that were recorded: a path the run never took is not
  checked, and the counter's first call after a start, which saw the
  state a fresh module has, passes.
- Only against the same code: a handler edited since gives `different`
  for a reason that is no fault. Replay says which it is: each record
  names the fingerprint of the code that answered it, stated by the
  sidecar in its READY (protocol 14), and replay's process states its
  own (`decision-failure-record.md`, "The handlers' fingerprint"). A
  difference with the same code is a handler that read what it was not
  given; the fingerprint misses imports it cannot read (a computed path,
  a `tsconfig` alias) and packages changed without the lockfile.
- Only what changed between the run and the replay: a file or a
  variable of the environment read by a handler gives the same answer
  if it holds the same value when replayed.

