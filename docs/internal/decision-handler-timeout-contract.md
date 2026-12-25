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
minutes. Since 2026-12-17 the line is required: a worker without one
is refused by the build, and there is no default (until then it was
30 seconds). The scanner refuses anything else, writes every worker's
limit into the project file (`worker_timeouts_ms`) and the manifest
(`timeout_ms`), and the server's build checks the table again
(`worker_timeouts_check`). Each in-flight worker carries its own
limit in ticks, given with its CALL; the run gets the whole of it.
Past it, the run ends `no_answer` and the worker's failure operation
is submitted. The run is stopped (`cancel = g`, rule H), and its
process aborts the run's `ctx.signal`; a process that has not answered
within `worker_stop_grace_ms` (`sidecar_response_timeout_ms`, 5
seconds) is killed with its process group, and what it sends after
the deadline is not read (`docs/guide/workers.md`, "How long a worker
may run").

Why a most: a running worker holds one of the server's worker
processes (4 by default) for as long as it runs, and a dead outside
service can hold all of them for the whole limit and the grace,
during which no other worker runs; dispatches wait in the server's 16
places, and once those are full every handle that dispatches one is
refused. A run is started once (owner, 2026-12-13): one whose process
ends is not run again, so one dispatch holds a process for one limit
at most, and the grace.

## Not decided here

- A cap on how many worker processes one worker may hold:
  `docs/plans/todo.md`.
