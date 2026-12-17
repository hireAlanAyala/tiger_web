# Sidecar Protocol Specification

The sidecar communicates with the server over shared memory (SHM).
This document is the complete adapter contract — everything a new
language implementation needs.

## Startup

The server creates two SHM regions:

| Region | Name | Purpose |
|--------|------|---------|
| Request | `tiger-{port}` | HTTP request dispatch (1-RT and 2-RT) |
| Worker | `tiger-{port}-workers` | Async worker dispatch + QUERY sub-protocol |

`{port}` is the port the server listens on. The sidecar receives the
request SHM name as CLI arg 1. The worker SHM name is
`{request_name}-workers`. Both regions are POSIX shared memory (POSIX
`shm_open` — `/dev/shm/` on Linux, kernel-managed on macOS).

Whoever starts the sidecar is given the two values it needs, the
request SHM name and the control socket path, as `SHM` and `SOCK`:
`tiger-web dev` sets them for the project's `start` hook, and a server
started with a sidecar command (`tiger-web start ... -- <command>`)
sets them in that command's environment.

A server that is killed leaves its two regions behind. The next server
on the same port removes and recreates them, so a machine holds one
pair per port.

## READY handshake

The sidecar receives the control socket path as CLI arg 2. After
connecting to it, the sidecar sends one READY frame. The server sends
no requests until it has accepted a READY: their clients get the
framework's failure page, saying nothing was changed and to try again
(`src/framework/failure_page.zig`).

Socket frame: `[len: u32 BE][crc32: u32 LE][payload]`, CRC as in
[CRC Convention](#crc-convention). READY payload (47 bytes):

```
[tag: u8 = 0x20][version: u16 BE][registry_checksum: u32 BE][process: u64 BE]
[handlers_fingerprint: u128 BE][build_digest: u128 BE]
```

- `version` is `protocol_version` (15, the build's digest).
- `process` is this sidecar process's id: 64 random bits, chosen anew
  by every process, never 0. The server refuses a READY whose id is 0
  or is another connected sidecar's. It names this id in the worker
  slots whose CALL is for this process (see
  [Worker Dispatch](#worker-dispatch), "Whose CALL").
- `registry_checksum` identifies the operation registry
  (`tigerweb/operations.json`) the sidecar was built from. Operations
  cross the wire as bare `u16` values, so a sidecar built from a different
  registry than the server binary would have every operation misread.
- `handlers_fingerprint` is a hash of the code this process answers
  with, taken once when it starts: the TypeScript SDK hashes the
  handlers' source it loads, the project's lockfile and its own source
  (`packages/ts/src/fingerprint.ts`). The server never refuses on it: it
  copies it into the failure record of each CALL the process answers,
  and `tiger-web replay` compares it with its own process's to say
  whether a different answer comes from changed code. 0 means unknown;
  an SDK that cannot say sends 0.
- `build_digest` names the build the sidecar's generated table is of.
  The scanner computes it when it writes the project file and the
  manifest, and writes it into both: in `tigerweb/manifest.json` it is
  `build_digest`, 32 lower-case hex digits. The adapter's codegen copies
  it from the manifest into the generated table, and the sidecar sends
  it unchanged; an adapter never computes it. The server compares it
  with the digest of the build it was compiled from and refuses another
  build's, logging both. Two builds of the same operations have the
  same `registry_checksum` and may still differ in their routes, the
  queries the server runs itself or the functions bound, so the registry
  check alone would not see it. The fix is to build the project again
  and start the server that build makes. A server left running across
  `tiger-web build` refuses the next sidecar it starts until it is
  restarted. Replay does not compare it.

`registry_checksum` is CRC32 (the same CRC as frames, no length
prefix) over these bytes for each operation, in ascending value order:

```
[value: u16 BE][name_len: u8][name: UTF-8]
```

Compute it from the registry the adapter actually dispatches with.
`packages/vectors/registry_checksum.json` holds a registry and its
expected checksum for testing an implementation.

The server answers a READY it refuses by closing the connection and
logging the reason. For a registry mismatch the log names both
checksums; for a build mismatch, both digests. The fix is to rebuild
the project against that server binary. Statuses are not part of the checksum: they cross the wire as
names.

## SHM Region Layout

```
RegionHeader (64 bytes)
  slot_count: u16 LE @ 0    — number of slot pairs in this region.
  _reserved:  u16 LE @ 2    — alignment padding.
  frame_max:  u32 LE @ 4    — maximum frame payload size (bytes).
  _pad:       56 bytes       — zero padding to 64 bytes.

SlotPair[slot_count] — one per concurrent dispatch slot:
  SlotHeader (64 bytes)
    server_seq:   u32 LE @ 0   — server bumps after writing a request.
    sidecar_seq:  u32 LE @ 4   — sidecar bumps after writing a response.
    request_len:  u32 LE @ 8   — payload length in request area.
    response_len: u32 LE @ 12  — payload length in response area.
    request_crc:  u32 LE @ 16  — CRC32 of (le_u32(request_len) ++ request[0..request_len]).
    response_crc: u32 LE @ 20  — CRC32 of (le_u32(response_len) ++ response[0..response_len]).
    slot_state:   u8     @ 24  — lifecycle: 0=free, 1=call_written, 2=result_written.
                                  (Request region only; the worker region leaves it 0.)
    _reserved:    7 bytes       — zero.
    owner:        u64 LE @ 32  — the sidecar process the CALL is for (its id
                                  from READY), or 0. Written by the server only.
    _pad:         24 bytes      — zero.

  request[frame_max]   — server writes CALL frames here.
  response[frame_max]  — sidecar writes RESULT/QUERY frames here.

Total region size: 64 + slot_count * (64 + frame_max * 2)
```

## CRC Convention

CRC32 (ISO 3309, same polynomial as zlib). Computed over:
```
le_u32(payload_length) ++ payload_bytes[0..payload_length]
```
The 4-byte length prefix is included in the CRC to detect corrupted
length fields (a corrupted length produces a CRC mismatch rather
than a garbage read).

## Seq Protocol

**Server writes a CALL:**
1. Write payload to `slot.request[0..len]`.
2. Set `request_len`, `request_crc`, `slot_state = call_written`, and
   `owner` to the id of the sidecar process the CALL is for.
3. Increment `server_seq` with release-store.
Sidecar busy-polls `server_seq` (setImmediate when active, setTimeout 1ms when idle).

**Sidecar detects a CALL:**
1. Acquire-load `server_seq`.
2. If `server_seq > last_seen_server_seq[slot]`: the slot changed.
   Record the new value as seen.
3. If `owner` is not your process id: the CALL is not yours. Skip it.
   Every sidecar process polls every slot, and the server gives each
   CALL to one of them. This is the whole rule that keeps two
   processes from running one request, and a process that has just
   started from running requests that were answered long ago.
4. If `request_crc` is 0: there is no CALL in the slot. Skip it. The
   server zeroes the CRC of every CALL it is done with (see below).
5. Validate `request_crc`.
6. Parse frame from `slot.request[0..request_len]`.

**Sidecar writes a RESULT:**
1. Write payload to `slot.response[0..len]`.
2. Set `response_len`, `response_crc`, `slot_state = result_written`.
3. Release fence (ARM: stores above visible before seq bump).
4. Increment `sidecar_seq` with release-store.
Server busy-polls `sidecar_seq` via `run_for_ns(0)` when slots are in-flight.

**Server detects a RESULT:**
1. Only on a slot it has a CALL outstanding on. The server keeps that
   in its own memory: `slot_state` is written by both sides and is not
   what the server trusts.
2. Acquire-load `sidecar_seq`. If it has moved since the CALL was
   written and `slot_state == result_written`: a response is there.
3. Validate `response_crc`.
4. Parse frame from `slot.response[0..response_len]`. A RESULT whose
   `request_id` is not the CALL's is skipped, and the server goes on
   waiting for the right one.

**Server is done with a CALL** (answered, or given up on: its sidecar
closed, or the response timed out):
1. Set `owner = 0`, `request_crc = 0` and `slot_state = free`. A
   RESULT that still arrives for it is ignored.

Memory ordering: the release-store on seq guarantees all prior
payload writes are visible to the other side's acquire-load.

## Frame Types

The request region and the worker region use the same frames:
`request_id` is 64 bits in every one. An id is never reused, so a
late frame from an earlier use of a slot can never be taken for an
answer to a later one.

### CALL (0x10) — server → sidecar

```
[tag: u8 = 0x10]
[request_id: u64 BE]
[name_len: u16 BE]
[name: name_len bytes]        — function name (e.g., "handle_render")
[args: remaining bytes]       — function-specific payload
```

### RESULT (0x11) — sidecar → server

```
[tag: u8 = 0x11]
[request_id: u64 BE]
[flag: u8]                    — see below
[data: remaining bytes]       — function-specific payload
```

| Flag | Value | Meaning | The client gets |
|------|-------|---------|-----------------|
| success | 0x00 | `data` is the function's result | the rendered page |
| failure | 0x01 | the sidecar ran the CALL and refused it (handler threw, a limit refused at the call, unknown operation); `data` is the reason as text, at most `failure_text_max` (1024) bytes | the failure page, "nothing was changed, trying again will not help", and nothing of the reason |
| route_declined | 0x02 | no handler's `route` accepted this request | the same response as an unknown URL |
| rerouted | 0x03 | the named operation's `route` declined and another's accepted; `data` is a `route_prefetch` result | the rendered page, after one more CALL |

With `failure`, the server writes `data` to its own log (`sidecar
failed: .<operation> (<stage>): <reason>`), cut to `failure_text_max`
and with unprintable bytes escaped. That log is where an operator reads
why a request failed; a sidecar's own output may go nowhere. Say which
function of which operation failed. The client is never sent the
reason.

A sidecar that sends `failure` is alive and ran the request, so the
same request fails the same way: the client is told trying again will
not help. Send it only for that. Failures a retry can mend (no sidecar,
one that died, no answer in time) the server sees itself, and tells the
client to try again.

`route_declined` is valid only in answer to a CALL that asked for
`route`: `route_prefetch`, or `handle_render` with a route section.
`rerouted` is valid only in answer to `handle_render` with a route
section. In answer to anything else either breaks the protocol: the
request fails, the sidecar's connection is closed and its process
killed.

### QUERY (0x12) — sidecar → server (worker SHM only)

Sent during worker execution when the worker calls `db.query()`.

```
[tag: u8 = 0x12]
[request_id: u64 BE]
[query_id: u16 BE]            — per-worker query counter
[sql_len: u16 BE]
[sql: sql_len bytes]
[mode: u8]                    — 0x00 = single row, 0x01 = all rows
[param_count: u8]
[params: type-tagged values]
```

### QUERY_RESULT (0x13) — server → sidecar (worker SHM only)

```
[tag: u8 = 0x13]
[request_id: u64 BE]
[query_id: u16 BE]
[row_set: remaining bytes]    — serialized rows (see Row Set Format)
```

A query the server could not run (SQL the database refuses, a
statement that writes, parameters that do not match) is answered with
no row set at all: the frame ends after `query_id`. An answer with no
rows still has its columns, so the two cannot be confused. The adapter
must give the worker an error for the first and "no rows" for the
second.

A worker that the server gave up on (its timeout passed) may still be running in
the adapter. Its slot can hold another worker's exchange by then.
Before writing a QUERY or a RESULT, check that the server's last frame
in the slot (the CALL or a QUERY_RESULT) carries this worker's
`request_id`, and drop the write if it does not.

## Type Tags

Used in SQL parameters and row set values. Each value is its tag (one
byte) followed by the bytes this table gives it. In SQLite a type belongs
to a value, not to a column: one column can hold NULL in one row and
text in the next, so every value carries its own tag.

| Tag | Value | Wire Format after the tag |
|-----|-------|-------------|
| integer | 0x01 | i64 LE (8 bytes) |
| float | 0x02 | f64 LE (8 bytes) |
| text | 0x03 | u16 BE length + UTF-8 bytes |
| blob | 0x04 | u16 BE length + bytes (an empty blob is length 0, not null) |
| null | 0x05 | nothing |

## Function-Specific Payloads

### The operation's context: its time, who is asking, its seed

The args of every CALL of an operation (`route_prefetch`,
`handle_render`, `worker_completion`) begin with its context, 72 bytes
(`operation_context_size`):

```
[now_ms: u64 BE]              — milliseconds since the Unix epoch, never 0
[visitor: 16 bytes LE]        — the browser's id; 0 for a completion or a cron's run
[user: 16 bytes LE]           — the user signed in; 0 for nobody (always 0 when visitor is)
[seed: 32 bytes]              — the operation's randomness; never all zeros
```

The server reads its clock once a tick and an operation takes that
reading when it starts. Every CALL of that operation carries the same
value: the two of a two-trip request agree, however long they are
apart. The adapter gives it to each function of the operation as
`now` (`req.now`, `msg.now`, `ctx.now`); a handler uses it instead of
the system clock. A worker's completion is an operation of its own,
with its own time. Worker CALLs carry none.

It is the wall clock, not an ordering: two operations may carry the
same time, and a later one an earlier time after the clock is set back.
It is not clamped. The server's log entry for the operation is stamped
with it, in seconds (rounded down). A value an adapter cannot give its
handlers exactly (the TypeScript SDK: 0, or past 2^53) is refused as a
failure.

A prefetch parameter whose manifest source is `{ "source": "now" }` is
this value, written as an integer: the server writes it into the params
of a 1-RT `handle_render`, and the adapter works it out from the time
it was sent.

`visitor` and `user` come from the request's signed cookie, `tiger_id`,
checked by the server once per request. A request without one, or
with one that does not verify, is a new visitor: the server makes an
id for it, the user is 0, and the response sets the cookie. The
adapter gives them to every function of a request as `visitor` and
`user`, 32 lowercase hex digits, with `user` null for 0; a completion
and a cron's run are given null for both (nobody's browser is asking).
An adapter refuses as a failure a request CALL with visitor 0, a
completion or cron with a visitor, and a user with no visitor.
Prefetch parameters `{ "source": "visitor" }` and
`{ "source": "user" }` are these ids as text (the user's as NULL when
0), written by the server into the params of a 1-RT `handle_render`.

`seed` is the operation's randomness: 32 bytes, the HMAC of the
operation's reference under the server's secret key, taken when the
operation starts. Every CALL of the operation carries the same seed; a
completion and a cron's run have their own. The adapter gives every
function of the operation `random` (`req.random`, `msg.random`,
`ctx.random`), which draws values from the seed by name: `id(name)`,
`int(name, n)`, `bytes(name, n)`. The derivation is fixed, and an
adapter must implement it exactly and pass
`packages/vectors/random_vectors.json`
(`src/framework/handler_random.zig`,
`docs/internal/decision-handler-random.md`). A seed of all zeros is
refused as a failure. Worker CALLs carry none.

### handle_render CALL args

```
[context: 72 bytes]           — the operation's context (above)
[operation: u16 BE]           — Operation enum value
[id: 16 bytes LE]             — entity UUID (u128)
[route_len: u16 BE]           — 0 = no route section
[method: u8]                  — only if route_len > 0: 0=get 1=put 2=post 3=delete
[path: route_len - 1 bytes]   — only if route_len > 0: request target, query string included
[params_len: u16 BE]          — 0 exactly when route_len is 0
[params: params_len bytes]    — what the server gave its own prefetch queries
[body_len: u16 BE]
[body: body_len bytes]        — JSON body
[row_set_count: u8]
[row_sets: ...]               — prefetch results (may be 0)
```

The route section says whether the handler's `route` still has to run.

- **Present (1-RT).** The server matched the route pattern and ran the
  prefetch queries itself; it has not run `route`. `body` is the
  request body as received. The adapter runs the operation's `route`
  on `method`, `path` and `body`. If it accepts, `handle` and `render`
  see the id and body that `route` returned (the request body when it
  returned none), exactly as they would after `route_prefetch`.

  The rows that follow were fetched before `route` ran, with
  parameters the server took from the request itself: the path's
  `:id`, fields of the raw body. `params` is what it used:

  ```
  [query_count: u8]
  per query: [param_count: u8][params: type tag + value, as in a row]
  ```

  Only `route` decides the id and body, so the adapter must work out
  the parameters the operation's queries call for from `route`'s
  result (the manifest lists them per operation, under `queries`) and
  compare them with `params`, byte for byte. If they differ, the rows
  are for the wrong parameters and must not reach `handle`: answer
  `rerouted` with this same operation's `route_prefetch` result. The
  server then runs the queries as declared and sends a second
  `handle_render`. A route that takes its id from the body is the
  usual case.

  If it returns null, another operation may share the pattern (list
  and search on one URL, told apart by the query string). The server
  only named the first. Try the other routes in the table as for
  `route_prefetch`: if one accepts, answer `rerouted` with its
  `route_prefetch` result, and the server runs that operation's
  queries and sends a second `handle_render` with no route section.
  If none accepts, answer `route_declined`.

  An id is 32 lowercase hex digits once its dashes are removed. The
  server matches a route whose path's `:id` is anything else as not
  matching, and does not ask the sidecar. A `route` that returns
  anything else as its id (a string of other characters or another
  length, uppercase, a value that is not a string) has not matched:
  go on as if it had returned null. Never pad, cut or read such an id
  as another: it is most often the client's, and names nothing. A
  `route` that returns no id (undefined, null or the empty string)
  gives the zero id.
- **Absent.** `route` already ran in a `route_prefetch` CALL (2-RT).
  `id` and `body` are final.

### handle_render RESULT data

```
[status_len: u16 BE]
[status: status_len bytes]    — status string (e.g., "ok", "not_found")
[session: u8]                 — 0=none, 1=sign in, 2=sign out
[user: 16 bytes LE]           — only after 1: the user to sign in as, never 0
[write_count: u8]
[writes: ...]                 — write_count × { u16 sql_len, sql, u8 param_count, params }
[dispatch_count: u8]
[dispatches: ...]             — dispatch_count × { u8 name_len, name, u16 args_len, args }
[html: remaining bytes]       — rendered HTML
```

`html` is the page `render` returned. A `render` that returns
anything but a string (an object, undefined, null, a number) fails its
request, as a promise does: answer `failure`. Never make a page of it
(`[object Object]`, an empty page).

`dispatch_count` is required, 0 when there are none. The server reads
the answer whole and refuses it whole, nothing applied, when it is cut
short or over a limit: more than `writes_max` writes, SQL that is empty
or over `sql_max`, a dispatch section that breaks the rules under
[Dispatch serialization](#dispatch-serialization-in-handle_render-result),
or a page over what its response carries (`page_max`). Nothing is cut.
The client gets the framework's failure page: "nothing was changed,
trying again will not help" for an answer cut short or over a limit;
"nothing was changed, please try again" when the server lacks room
now (no room among the dispatches waiting, no large response buffer
free).
An adapter should refuse the same at the handler's call, so that the
developer sees the limit where their code met it.

The session part signs the browser in as a user or out. The server sets
the cookie only once the answer's writes have committed and the page is
sent (or the page that says the writes were saved but not shown), with
the same visitor and the new user (0 after a sign-out). A session byte
other than 0, 1 or 2, a sign-in as user 0, and any session change from a
`worker_completion` or a cron's run (which have no browser) are refused
as a broken protocol.

An answer that does not parse, or is over one of these limits, breaks
the protocol: after its request is answered the server closes the
sidecar's control socket and kills its process (SIGKILL), and its
supervisor starts another (requests still waiting on it are told nothing was changed,
please try again). So an adapter must refuse at the call everything
the server would refuse here. Three refusals do not close the
connection, because an adapter cannot always see them coming: a
dispatch naming no worker, writes or dispatches from an operation that
does not write, and a Datastar request's page within a full page's
budget that does not fit once encoded (each line of it is a data line of
its own, 15 bytes more per line break). The same holds for a route result: one that does not parse
or whose declarations are over a limit closes the connection; a route
body over `body_max` does not. So does a `route_declined` or `rerouted`
answer to a CALL that carried no route.

### worker_completion CALL args

A worker has answered, or will not: run the `handle` of the worker's
own operation. This is not a request, so there is no route, no
prefetched rows, and nobody to render for.

```
[context: 72 bytes]           — this completion's context (above): its own time and seed, not its dispatch's
[operation: u16 BE]           — the worker's operation
[id: 16 bytes LE]             — the id the worker was dispatched with
[outcome: u8]                 — 0=returned, 1=failed, 2=no_answer
[body_len: u16 BE]
[body: body_len bytes]        — the worker's return value (JSON); empty unless returned
```

The adapter gives `handle` a context with `id`, with `now`, with
`outcome` (the byte's name: `"returned"`, `"failed"` or `"no_answer"`),
and with `body`, the worker's return value, which may be read only when
the outcome is `returned`: read after any other, it throws, and the
completion fails. A body with another outcome, or an outcome past 2,
fails the CALL. What a failed worker threw is in the server's log and
is not passed on.

`failed` is a worker that threw, returned more than fits, or asked too
many queries. `no_answer` is a worker that did not answer within its
timeout, or whose process ended under it once too often. A worker's timeout is 30
seconds unless its annotation is followed by a `// timeout` line (a
whole number of seconds or minutes, `// timeout 2m`, from 1 second to
10 minutes; the build refuses any other and writes each worker's into
the project file and into its manifest entry as `timeout_ms`). It
counts from the CALL, and each run of the worker gets the whole of it.
The server stops waiting and runs the completion handler; the adapter
is not told, and the worker function goes on running. If a QUERY or
RESULT for that CALL arrives later it is refused (see "A worker that
the server gave up on" above).

A long timeout has a cost: a running worker holds one of the server's
16 worker slots for as long as it runs, so a worker waiting on a
service that has gone down holds its slot for its whole timeout, and
while every slot is held no other worker runs and every handle that
dispatches one is refused. Set it to what the job needs.

The RESULT data has the layout of the handle_render RESULT: status,
writes, dispatches (a completion may dispatch the next worker). The
html is ignored.

### route_prefetch CALL args (2-RT first half)

```
[context: 72 bytes]           — the operation's context (above): the second CALL carries the same
[method: u8]                  — 0=GET, 1=PUT, 2=POST, 3=DELETE
[path_len: u16 BE]
[path: path_len bytes]
[body_len: u16 BE]
[body: body_len bytes]        — raw request body
```

### route_prefetch RESULT data (2-RT first half)

```
[operation: u16 BE]
[id: 16 bytes LE]
[body_len: u16 BE]
[body: body_len bytes]        — JSON body (may differ from request body)
[query_count: u8]
[queries: ...]                — query_count × { mode:1, sql_len:2, sql, param_count:1, params }
[key_count: u8]
[keys: ...]                   — key_count × { key_len:1, key_bytes, mode:1 }
```

The queries are in the order the handler's `prefetch` made them, and
`keys[i]` is the name it returned `queries[i]` under: one key per
query. The server runs the queries in that order and sends the row
sets back in it. A prefetch declares the same queries, under the same
names, on every request (the build's manifest lists them, `keys` on
the prefetch annotation); an adapter refuses a prefetch that returns a
promise or anything that is not one of its queries, and answers
`failure`.

## Worker Dispatch

The worker SHM uses the same slot layout and frame format as the
request SHM. Differences:

- **Slot count**: `max_in_flight_workers` (default 16), read from region header.
- **CALL**: server sends worker function name + args (the id and the
  body the handler dispatched).
- **QUERY sub-protocol**: during worker execution, the sidecar may
  send QUERY frames (0x12) and wait for QUERY_RESULT (0x13). The
  slot alternates between sidecar-writes and server-writes. Each
  exchange bumps the respective seq counter. See diagram below.
- **RESULT**: terminates the worker execution. Tag 0x11 marks completion.
- **Maximum QUERY round-trips**: 64 per worker execution
  (`worker_queries_max`). The 65th is answered as a query that could
  not run, the database is not asked, and the worker has failed:
  whatever it sends after that is ignored.

### Worker QUERY sequence diagram

```
Server                          Sidecar (worker slot N)
  │                                │
  ├─── CALL ──────────────────────►│  server writes slot.request, bumps server_seq
  │                                │  sidecar detects server_seq > last_seen
  │                                │  sidecar starts async worker function
  │                                │
  │                                │  worker calls db.query(sql, params)
  │◄── QUERY ─────────────────────┤  sidecar writes slot.response (tag 0x12), bumps sidecar_seq
  │                                │
  │    server detects sidecar_seq  │
  │    server executes SQL         │
  │                                │
  ├─── QUERY_RESULT ──────────────►│  server writes slot.request (tag 0x13), bumps server_seq
  │                                │  sidecar detects server_seq, reads rows
  │                                │  worker resumes with query result
  │                                │
  │                                │  (repeat for more db.query calls)
  │                                │
  │                                │  worker function returns
  │◄── RESULT ────────────────────┤  sidecar writes slot.response (tag 0x11), bumps sidecar_seq
  │                                │
  │    server detects RESULT       │
  │    worker dispatch completed   │
```

**Whose CALL**: a worker slot's header holds `owner: u64 LE @ 32`, as a
request slot's does: the id of the process its CALL is for, or 0. The server writes it with the
CALL and sets it back to 0 when the worker's run is over (answered,
past its deadline, or its process gone). The whole rule for an
adapter:

- Run the CALL of a slot whose `owner` is your id and whose
  `request_crc` matches. Run no other. A process that starts later
  finds finished workers' CALLs still in their slots, and a second
  process sees every slot: neither may run them.
- Never write `owner`.
- Answer a frame by storing that frame's `server_seq` in
  `sidecar_seq`, after the answer and its CRC. Do not add one to what
  was there: the process before you may have died between a frame and
  its answer.

When a process ends with a worker running, the server gives the worker
to a ready process again (three runs at most), with a new CALL.

**Turn tracking**: the seq counters determine whose turn it is.
After the server bumps `server_seq` (CALL or QUERY_RESULT), the
sidecar's next write to `response` is expected. After the sidecar
bumps `sidecar_seq` (QUERY or RESULT), the server's next read from
`response` is expected. The adapter polls `server_seq` changes to
detect QUERY_RESULT arrivals.

### Worker CALL args

```
[tag: 0x10]
[request_id: u64 BE]
[name_len: u16 BE]
[name: bytes]                 — worker function name (e.g., "charge_payment")
[args: remaining bytes]       — as dispatched: [id: 16 bytes LE][body: JSON]
```

The worker function is given the id and the parsed body. No time: a
worker runs outside any operation, and its CALL is not one.

### Worker RESULT data

Same as standard RESULT frame. With the success flag, `data` is the
worker's return value as JSON, at most `worker_result_max` bytes: a
longer one is not cut short, the worker counts as failed. With the
failure flag, `data` is an error text for the server's log.

### Dispatch serialization (in handle_render RESULT)

When a handler calls `worker.xxx(id, body)`, the dispatch is
serialized in the handle_render RESULT's dispatch section:

```
[dispatch_count: u8]
[dispatches: dispatch_count × {
  name_len: u8
  name: name_len bytes        — worker function name
  args_len: u16 BE
  args: args_len bytes         — [id: 16 bytes LE][body: JSON]
}]
```

`id` is the entity the work is about, in the encoding of the
handle_render CALL's `id`. The worker receives it, and so does the
handler that completes the worker, whether the worker answered or not.

The server refuses the whole RESULT (the client gets the failure page
saying trying again will not help, no write is
applied, nothing is logged) when the section is not exactly this:

- more than 4 dispatches;
- a name that is empty or longer than 64 bytes, or args longer than
  4096 bytes or shorter than the 16 bytes of the id;
- an entry that is cut short;
- a name that is not one of the project's workers (an operation with a
  `[worker]` phase). The worker's own operation is the one whose
  `handle` and `render` run when the worker has answered.

## Row Set Format

Returned in QUERY_RESULT and in handle_render CALL row sets.

```
[column_count: u16 BE]
[columns: column_count × {
  name_len: u16 BE
  name: name_len bytes
}]
[row_count: u32 BE]
[rows: row_count × {
  values: column_count × {
    type_tag: u8               — TypeTag enum value
    value: the bytes the tag gives it (see Type Tags)
  }
}]
```

A column has no type of its own: read each value by its own tag.

## Constants

| Name | Value | Description |
|------|-------|-------------|
| `frame_max` | 262144 (256 KB) | Maximum payload per slot |
| `protocol_version` | 15 | Sent in READY; the server refuses any other |
| `operation_context_size` | 72 | The operation's time, visitor, user and seed that begin the args of route_prefetch, handle_render and worker_completion |
| `session_user_size` | 16 | The user a handle answer's sign-in names |
| `pipeline_slots_max` | 8 (default) | Request SHM slot count |
| `max_in_flight_workers` | 16 | Worker SHM slot count |
| `worker_queries_max` | 64 | Max QUERY round-trips per worker |
| `worker_name_max` | 64 | Max worker function name length |
| `dispatches_per_handle_max` | 4 | Max dispatches in one RESULT |
| `worker_args_max` | 4096 | Max dispatch args: the 16-byte id and the JSON body |
| `worker_result_max` | 4096 | Max worker return value (JSON) |
| `sql_max` | 4096 | Max SQL of one statement, at least 1 byte: a write, a prefetch query, a worker query |
| `parameters_max` | 255 | Max parameters of one statement |
| `writes_max` | 21 | Max writes in one handle answer |
| `queries_max` | 16 | Max queries a prefetch declares |
| `declarations_max` | 131072 (128 KiB) | Max encoded queries and keys of a route_prefetch RESULT |
| `cell_value_max` | 65535 | Max text or blob value, in a row or a parameter |
| `columns_max` | 32 | Max columns of a row set |
| `column_name_max` | 128 | Max column name length |
| `body_max_default` | 4096 | A route body's limit unless the project sets `body_max` (1,024 to 65,535) in `.tigerweb` |
| `page_max` | 130688 | Max page of a full-page response (130,672 framed for Datastar); over 65,152 it borrows a large buffer, refused when none is free |

These limits come from `packages/vectors` (the TypeScript SDK reads
them from its generated `protocol_generated.ts`): take them from there,
not from this table.

## Implementing an Adapter

An adapter must:

1. **Open SHM regions**: POSIX `shm_open` of the name given (`SHM`,
   `/tiger-{port}`) + `mmap`.
   Read `slot_count` and `frame_max` from the region header.
2. **Poll request slots**: scan for `server_seq > last_seen`, skip a
   slot whose `request_crc` is 0, validate CRC, parse CALL, dispatch to
   handler, write RESULT, bump `sidecar_seq`.
3. **Handle two CALL types**:
   - `handle_render` (name = "handle_render") — run `handle` and
     `render`; first run `route` when the CALL carries a route section.
   - `route_prefetch` (name = "route_prefetch") — 2-RT first half: try
     each route in the table, answer `route_declined` if none accepts.
     A route whose id is not one has not accepted (see
     [handle_render CALL args](#handle_render-call-args)).
4. **Optionally poll worker slots**: same protocol, different region.
   Worker CALLs name the worker function. QUERY sub-protocol for
   database reads during worker execution.
5. **Signal readiness**: connect to the control socket and send READY
   (see [READY handshake](#ready-handshake)). Keep the socket open:
   the server treats its close as the sidecar dying.
6. **Exit when the control socket closes.** The server is gone or has
   refused the READY, and nothing more will arrive. A sidecar that
   stays keeps polling the shared memory of a server that no longer
   exists. Whoever started it starts another.
