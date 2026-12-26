# Every limit

<!-- Written by `./zig/zig build reference` from the table in
src/framework/limits.zig, whose values are the constants themselves.
Do not edit: change the constant or its words there, and build this
page again. -->

Everything in the framework has a limit, and each is a number fixed
when the server is built. Going past one is refused whole, with
nothing applied and nothing cut: a build error where the build can
see it, an error at the call in the SDK, and the framework's failure
page from the server.

Each line is one limit: what it bounds, the number, one sentence of
why, and the constant's name in the framework's source, where the
whole reasoning is written beside it.

## Requests

- **A request's body, when the project sets no `body_max`:** 4,096 bytes (4
  KiB). The default of a project's own limit, which `body_max` in `.tigerweb`
  sets. `body_max`
- **The least a project's `body_max` may be:** 1,024 bytes (1 KiB). A smaller
  limit refuses ordinary forms, and is far more likely a slip than a wish.
  `body_max_floor`
- **The most a project's `body_max` may be:** 65,535 bytes. A body's length is
  two bytes on the wire, so a longer one could not reach a handler.
  `body_max_ceiling`
- **A request's line and headers:** 8,192 bytes (8 KiB). A request with longer
  headers is refused, however its bytes arrive, and its sender told so.
  Nothing sets it. `max_header_size`
- **What a client may still send of a request over a limit and read the page
  that says so:** 67,108,864 bytes (64 MiB). It is read and dropped; past it
  the connection is cut, and the browser shows an error of its own.
  `refusal_bytes_max`
- **The time a client has to finish sending a request over a limit and read
  the page that says so:** 30 seconds. A connection held longer would be one
  fewer for everyone else. `refusal_time_max_ms`
- **Connections open at once:** 128. Every connection's buffers are allocated
  when the server starts. `connections_max`
- **The time a handler has to answer one call (a route, a prefetch, a handle
  with its render):** 5 seconds. A handler runs synchronously and its process
  answers one call at a time, so a handler allowed longer would hold every
  request queued behind it. `sidecar_response_timeout_ms`
- **The time a request waits for its turn (a free slot, a sidecar that is
  starting, the mutation before it) before its last call to a handler:** 10
  seconds. Past it the request is told nothing was applied, and may be sent
  again; a request that waited longer would be answered after its visitor gave
  up. `request_deadline_ms`
- **One call to a handler (the request and the rows its prefetch read), and
  one answer (status, writes, dispatches and page):** 262,144 bytes (256 KiB).
  The query whose rows do not fit fails, and the request with it; an answer
  over it is refused whole. `frame_max`
- **An action's name:** 255 bytes. The build refuses a longer one, and a
  worker's failure action is sized to carry the longest. `operation_name_max`

## Pages

- **A page a handler renders:** 130,560 bytes. A page over a connection's own
  64 KiB borrows a 128 KiB buffer; a larger page fills a response the client
  waits on whole, so paginate. `http_response.page_max`
- **A live page, as one event of its stream:** 65,041 bytes. A stream never
  borrows a larger buffer: one per stream would be held for the stream's whole
  life. `stream_page_max`
- **Pieces a render writes on `page`:** 16. A render sends a picture, an
  instruction or two and a few values. `items_max`
- **The selector of `page.html(markup, { append: selector })` and
  `page.remove`:** 256 bytes. A selector names one element its page marked
  beforehand, by an id or a class. `selector_max`

## A project's files

- **One file of a project's `assets/`:** 4,194,304 bytes (4 MiB). What a page
  should make a browser fetch in one piece; a larger file wants ranges and a
  server made for files, and the build refuses it by name. `file_size_max`
- **A project's files together, as they are served:** 16,777,216 bytes (16
  MiB). The files are compiled into the server and held in its memory; the
  build refuses a project over it, with the sizes. `files_size_max`
- **The files of a project's `assets/`:** 1,023. A project with more is
  serving a tree, not a page's files; the build refuses it. `assets_max`
- **A file's address: `/assets/`, its path, the digest and its extension:**
  256 bytes. A path under `assets/` of 200 bytes is deeper than any tree of a
  page's files; the build refuses a longer name. `path_size_max`
- **The directories under a project's `assets/`:** 4,096. Room for every file
  in a directory of its own; the build stops listing past it and names the
  directory it was listing. `assets_directories_max`
- **Entries under a project's `assets/`: files, directories, links and hidden
  files:** 16,384. Room for every file and directory and two hidden files
  beside each directory; the build stops listing past it and names the
  directory it was listing. `assets_entries_max`

## Database

- **Queries one prefetch declares:** 16. A page reads a few things; a prefetch
  that needs more is a design problem for the handler. `queries_max`
- **Writes one handle makes:** 21. A handler that needs more is a design
  problem for the handler, not a cap to raise per project. `writes_max`
- **The SQL of one statement:** 4,096 bytes (4 KiB). The longest statement a
  handler writes by hand is far shorter. `sql_max`
- **Parameters of one statement:** 255. The count is one byte on the wire and
  in the log. `parameters_max`
- **Columns of a query's rows:** 32. A query of more fails. `columns_max`
- **A column's name in a query's rows:** 128 bytes. A longer name read from
  the database fails the query. `column_name_max`
- **One text or blob value, read or written:** 65,535 bytes. One limit for
  reading and writing, so that anything a write stores, a read returns.
  `cell_value_max`
- **The queries a prefetch declares when it runs (two trips), encoded: SQL and
  parameter values:** 131,072 bytes (128 KiB). Sixteen queries of the longest
  SQL, each with a 4,000-character search bound, fit. `declarations_max`

## Workers

- **Workers one handle dispatches:** 4. A handle whose dispatches do not fit
  is refused, nothing applied. `dispatches_per_handle_max`
- **Workers dispatched by the action a worker names, or by its failure
  action:** 1. It takes the worker's place, so it never waits for room; more
  is a request's or a cron's to dispatch. `submitted_dispatches_max`
- **A worker's name:** 64 bytes. The SDK refuses a longer one at the call.
  `worker_name_max`
- **What a dispatch gives its worker: a 16-byte id, then its data as JSON:**
  4,096 bytes (4 KiB). The SDK refuses more at the call, where the server
  would refuse it at the answer. `worker_args_max`
- **The data a worker gives the action it names:** 4,096 bytes (4 KiB). It
  arrives as that action's body, so the project's `body_max` must hold it.
  `worker_result_max`
- **The body of a worker's failure action:** 8,616 bytes. The framework makes
  room for it whatever the project's `body_max`, so no setting changes for it.
  `worker_failure_body_max`
- **Queries one worker's run makes:** 64. A worker that asks for one more has
  failed. `worker_queries_max`
- **The least a worker's `// timeout` may be:** 1 second. The smallest the
  directive can say. `worker_timeout_min_ms`
- **The most a worker's `// timeout` may be:** 10 minutes. A running worker
  holds a worker process and one of the places for dispatches for as long as
  it runs, and both are shared by every worker. `worker_timeout_max_ms`
- **The time a worker past its timeout has to stop before its process is
  killed:** 5 seconds. The patience the server has for any answer from handler
  code, one number. `worker_stop_grace_ms`
- **Dispatches held at once: waiting, running, or waiting for the action of
  their end:** 16. A request's or a cron's handle whose dispatches do not fit
  is refused, nothing applied. `in_flight_workers_max`
- **Dispatches held past those in flight: their failure action was refused, or
  lost twice, and they wait for new handler code or a restart:** 16. One
  worker's broken failure action cannot take the places every other worker
  needs; past these, held dispatches take places of those in flight.
  `held_max`
- **Times an action submitted for a dispatch may be lost (its process closed,
  its time ran out) before the loss is taken for its own doing:** 2. One loss
  can be an accident of a process many actions share; a second for the same
  dispatch is not. `submitted_lost_max`
- **Worker processes, when `--workers` is not given:** 4. A project's workers
  mostly wait on an outside service, so a few cover ordinary traffic.
  `worker_processes_default`
- **The most `--workers` may be:** 16. A run holds one of the places for
  dispatches, so a process past that many could never run.
  `worker_processes_max`

## Crons

- **Crons in a project:** 16. The server runs one cron at a time, so the last
  of them waits for all the others. `crons_max`
- **The least a cron's `// every` may be:** 1 second. The smallest the
  directive can say. `cron_interval_min_ms`
- **The most a cron's `// every` may be:** 1 day. The schedule is not kept
  across a restart, so a longer interval would promise a period the server
  does not keep. `cron_interval_max_ms`
- **The longest wait after a cron's run failed, unless its interval is
  longer:** 5 minutes. A cron whose cause has passed resumes within minutes,
  unattended. `cron_backoff_max_ms`

## Live pages

- **Live pages open at once:** 64. Half the connections, so streams can never
  shut out the requests the pages themselves make. `live_streams_max`
- **Live pages one visitor holds:** 4. A browser opens at most 6 connections
  to a host, and 2 are left for the page's own requests.
  `live_streams_per_visitor_max`
- **The least time between two renders of one live page:** 500 ms. A change is
  seen within half a second, about as soon as a reader notices.
  `live_render_gap_ms`
- **How long a live page's stream lasts before the browser opens it again:**
  10 minutes. Places rotate, and the visitor's cookie is read again when it
  reopens. `live_lifetime_ms`
- **The longest a live page's stream is silent:** 30 seconds. Proxies close a
  connection idle for long; this is half the shortest common idle limit.
  `live_heartbeat_ms`

## Sessions

- **How long a sign-in lasts:** 30 days. A month is the longest a stolen copy
  of the cookie is good for even when no one revokes it. `session_lifetime_ms`
- **The key in `SECRET_KEY`, which signs cookies and seeds handlers'
  randomness:** 32 bytes. The server refuses to start with a key of any other
  length. `auth_key_length`

## The failure record

- **Failures kept, when `--failures` is not given:** 256. The newest are kept;
  each has its room reserved on the disk at start. `slots_default`
- **Records `tiger-web dev` keeps, calls and failures together:** 4,096.
  Successes share the ring there, so it is larger. `slots_development`
- **The most `--failures` may be:** 16,384. It bounds the scan at start and
  the disk a server reserves. `slots_max`
