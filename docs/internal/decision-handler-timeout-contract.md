# Decision: Handler and Worker Time Limits

2026-12-10. This replaces the earlier text of this file, which gave
every handler a 5-second default that a `@timeout(ms)` decorator could
raise, and left the stuck-process case to a supervisor health bound.
That text assumed handlers would be written with decorators and that
long work would run in a request handler, because there were no
workers. Neither holds now: handlers are plain functions found by
`// [phase] .operation` comments, and work that takes long has its own
place, the worker.

## Request handlers: one limit, 5 seconds

A sidecar process has 5 seconds to answer each CALL of a request:
route, a prefetch's declarations, handle with its render
(`protocol.sidecar_response_timeout_ms`). No handler can change it.

Why one limit: route, prefetch, handle and render are synchronous
(the build and the SDK refuse an `async` one), and a process runs one
CALL at a time. A handler allowed 30 seconds would hold every request
queued behind it on that process past its own 5. The limit protects
the requests that did nothing wrong.

A handler past the limit has its process killed and another started;
the request gets the failure page
(`docs/internal/decision-sidecar-fault-model.md`). That also closes
the old "stuck process" gap: a process in an endless loop is killed at
the first CALL it does not answer, so no supervisor health bound is
needed.

Work that takes long belongs in a worker. The build says so when a
`// timeout` line follows a request handler's annotation.

## Workers: the developer's limit, with a most

A worker is `async`, runs beside other work, and waits on services by
nature, so one number does not fit every worker. The developer states
it after the annotation:

```ts
// [worker] .process_image
// timeout 2m
```

A whole number of seconds (`s`) or minutes (`m`), from 1 second to 10
minutes; 30 seconds when there is none. The scanner refuses anything
else, writes every worker's limit into the project file
(`worker_timeouts_ms`, the default written out) and the manifest
(`timeout_ms`), and the server's build checks the table again
(`worker_timeouts_check`). Each in-flight worker carries its own
limit in ticks, given with its CALL; every run gets the whole of it.
Past it, the completion handler runs with the failure; the worker
function is not interrupted, and what it sends afterwards is refused.

Why a most: a running worker holds one of the server's 16 places for
workers for as long as it runs, and a dead outside service can hold all
16 for the whole limit, during which no other worker runs and every
handle that dispatches one is refused. A worker whose process ends is
run again with its whole limit, up to three runs, so one dispatch can
hold its place for three limits. `protocol.zig` works the worst case
out beside the number.

## Not decided here

- Telling the sidecar a worker timed out (an abort signal), so its
  function stops: `docs/plans/todo.md`.
- A cap on how many places one worker may hold: `docs/plans/todo.md`.
