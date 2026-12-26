# Sidecar Protocol Specification

The sidecar communicates with the server over shared memory (SHM).
This document is the complete adapter contract — everything a new
language implementation needs.

What this protocol calls an **operation** is what a user of the
framework calls an **action**: the same thing, one name in the
handlers, the browser and the guide, the other in the wire, the
registry (`operations.json`), the manifest and the log. An adapter
reads and writes the wire's names as they are below, and shows its
users the word action.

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
[CRC Convention](#crc-convention). READY payload (48 bytes):

```
[tag: u8 = 0x20][version: u16 BE][registry_checksum: u32 BE][process: u64 BE]
[handlers_fingerprint: u128 BE][build_digest: u128 BE][role: u8]
```

- `version` is `protocol_version` (26: a failure's class, the first
  byte of a failure's data; since 25, rule H, the hand-off, in both
  regions, 24 having brought it to the request region; since 22,
  `process` is the id the server started the process with).
- `process` is this sidecar process's id, never 0: the one the server
  started it with, given in its environment as `TIGERWEB_PROCESS`
  (decimal; another each time the server starts a process). A server
  that starts its sidecars (`start ... -- <command>`, and `tiger-web
  dev`) pairs only a process it started and has not reaped: the id must
  be one it gave, in the role it gave it with, and the kernel must put
  the process on the connection in that process's process group (it
  reads the peer's pid when the server accepts the connection, and that
  pid's group), and the process on the connection must be that process
  itself, the one the server started: not one it started (an `sh -c`
  that does not `exec`, `npx`). Such a READY stops the server, which
  says to start the sidecar with `exec` and no wrapper: whatever maps
  the shared memory has to be the process whose end the server sees
  when it reaps it. A process that forks after it connected and leaves
  its mapping to its child is not caught: an adapter must not do it.
  It kills a process it gives up on by this id, which is its process
  group: a sidecar keeps every process it starts in its group. A
  process that leaves its group (`setsid`, a start hook that
  daemonizes) is not reached by that kill, and one that left before it
  connected, or that runs in another pid namespace (`docker run`), is
  refused. A worker process is started only so: without
  `TIGERWEB_PROCESS` the SDK's worker host refuses to start. A request
  process someone else runs (`--sidecar` without `--`) draws 64 random
  bits for itself; that server pairs it unchecked, never kills it, and
  pairs no worker process. The server refuses a READY whose id is 0 or
  is another connected sidecar's. It names this id in the worker slots
  whose CALL is for this process (see [Worker Dispatch](#worker-dispatch),
  "Whose CALL").
- A process that cannot start sends no READY: it exits. Why, it writes
  as text (UTF-8, at most 8 KiB) in the file `TIGERWEB_START_FAILURE`
  names in its environment, when the server gave one, and prints nothing
  of it. The server reads the file as it reaps the process, and says one
  reason once however many starts fail for it. The server made the file,
  empty: a process that does not find it there prints the reason instead,
  and never makes it. The server shows the first line, and the first that
  begins with `-->` (`--> path:line:column`), when it says the reason
  again in short.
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
- `role` is what this process is for: 1 `requests`, 2 `worker`. The
  server starts each process with `TIGERWEB_ROLE` in its environment,
  beside `SHM` and `SOCK` (`requests` or `worker`; a sidecar started
  without it refuses to start), and the process sends it back here. A request process is given
  request CALLs and never a worker's; a worker process is given
  workers' CALLs, one at a time, and never a request's. Any other byte
  is refused as a READY of the wrong length is, and so is a worker
  process past `worker_processes_max` ready ones.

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

The two regions have the same layout, and both follow rule H, the
hand-off (below): the request region, and the worker region (see
Worker Dispatch, where two of the words carry a run's queries).
`packages/vectors/shm_layout.json` (`handoff_region`) is the contract,
written from `src/framework/shm_layout.zig`.

```
Both regions (rule H, since protocol 25)

RegionHeader (a block of 64 KiB)
  slot_count: u16 LE @ 0    — number of slots in this region (1 to 32).
  _reserved:  u16 LE @ 2    — zero.
  frame_max:  u32 LE @ 4    — maximum frame payload size (bytes), a multiple of 64 KiB.
  zero to the end of the block.

Slot[slot_count]:
  SlotHeader (a block of 64 KiB)
    assignment:   u64 LE @ 0   — 0: free. g: assignment g stands. Server.
    owner:        u64 LE @ 8   — the process g is for (its id from READY).
                                  Server, only while assignment is 0.
    cancel:       u64 LE @ 16  — g: assignment g is cancelled. Server.
    reply:        u64 LE @ 24  — worker region: g + k, the answer to the run's
                                  k-th QUERY stands. Server. 0 in the request region.
    done:         u64 LE @ 32  — g: the process has finished with g. Process.
    turn:         u64 LE @ 40  — worker region: g + k, the run's k-th QUERY
                                  stands. Process. 0 in the request region.
    request_len:  u32 LE @ 48  — the CALL's length. Server, while it holds the slot.
    request_crc:  u32 LE @ 52  — CRC32 of (le_u32(request_len) ++ request[0..request_len]).
    response_len: u32 LE @ 56  — the answer's length; 0: finished with nothing.
                                  Process, while it holds the slot.
    response_crc: u32 LE @ 60  — CRC32 of (le_u32(response_len) ++ response[0..response_len]).
    zero to the end of the block.

  request[frame_max]   — the server writes CALL frames here (and, in the
                         worker region, QUERY_RESULTs).
  response[frame_max]  — the process writes RESULT frames here (and, in
                         the worker region, QUERYs).

Total region size: 65536 + slot_count * (65536 + frame_max * 2)
```

Blocks are 64 KiB aligned, so with 4, 16 or 64 KiB pages each area of
a slot gets pages of its own. A process opens the object twice, once
read-write and once read-only, and checks that both descriptors have
the same inode. It maps everything from the read-write one, then maps
the region header and every request area again in place from the
read-only one. Writing into a request area then crashes the process,
and `mprotect` cannot make it writable again.

## CRC Convention

CRC32 (ISO 3309, same polynomial as zlib). Computed over:
```
le_u32(payload_length) ++ payload_bytes[0..payload_length]
```
The 4-byte length prefix is included in the CRC to detect corrupted
length fields (a corrupted length produces a CRC mismatch rather
than a garbage read).

## Rule H, the hand-off (both regions)

Each slot, both areas included, is held by the server or by one
process, never by both. Holding passes from one side to the other
only through a store of a single word:

- **Publish.** The server hands a free slot to a process by storing an
  **assignment** number `g` for the CALL in it. Numbers go up by 128
  from 128 and none repeats within a region.
- **Done.** The process hands the slot back by storing **`done = g`**,
  whether it answered, skipped the CALL or could not read it. That
  store comes after everything else it writes for `g`; from then on
  it neither writes to the slot nor reads from it (the answer's
  length included) until a later assignment there is its own.
- **Reap.** A process that dies without storing `done` keeps the slot
  until the server has reaped it. The process mapping the region is
  the server's child (see READY above), so once it is reaped it can
  run no further instruction.
- **Cancel.** To give a CALL up the server stores `cancel = g`. This
  is a request, not a takeback: the slot remains the process's until
  `done = g` arrives.

Every load and store of the six words is an atomic with sequentially
consistent ordering (C `__ATOMIC_SEQ_CST`, Zig `.seq_cst`, Rust
`Ordering::SeqCst`). The host's 8-byte atomics have to be lock-free;
an adapter should fail to build where they are not. The lengths, the
CRCs and the two areas are ordinary memory. Only the side holding the
slot writes them, and the word stores order those writes for the
other side, so no compare-and-swap or fence is needed. Words are only
ever compared for equality, so an old value never matches a new one.

**Server publishes** (only into a free slot, `assignment` 0):
1. Write the frame into `request`, then set `request_len` and
   `request_crc`.
2. Store `owner = P`.
3. Store `assignment = g`; this is the publish itself.

**Process takes** (for each slot it remembers `seen`, the assignment
it looked at last, and `ran`, the request id it last ran there):
1. Read `assignment` as `a`. If `a` is 0 or is `seen`, leave the slot.
2. Read `owner` as `o`.
3. Read `assignment` a second time. If it is no longer `a`, leave the
   slot and try it on the next poll, with `seen` unchanged. The
   server's two stores (`owner`, then `assignment`) are separate, so
   `o` is known to belong to `a` only when both reads of `assignment`
   agree.
4. Set `seen = a`. If `o` is some other process's id, leave the slot.
   If it is yours, the slot is yours until you store `done = a`.
5. Read `request_len` and `request_crc`, copy that many request bytes
   into memory of your own, and check the length, CRC and tag on that
   copy. If any check fails, finish with nothing. Handlers only ever
   see the copy, not the shared area.
6. If the copy's request id is `ran`, finish with nothing; otherwise
   set `ran` to it.
7. Read `cancel`. If it is `a`, finish with nothing and do not run.
8. Run the CALL.

**Process finishes**: first confirm that `assignment` is still `a`
and `owner` is still your id; if either changed the server is broken,
so abort without storing anything. To answer, write the RESULT into
`response`, set `response_len` and `response_crc`, and store
`done = a`. To finish with nothing, set `response_len` to 0 and its
CRC, and store `done = a`. Once `done` is stored, touch nothing of the
slot under `a` again: keep, in your own memory, which assignment you
hold each slot under, and refuse any write under one you have
finished.

**Server reads** once it sees `done == g`. If the CALL is still
waiting, it copies `response_len` bytes into its own buffer and checks
the length, the CRC and the request id on that copy. A whole answer
goes on to the request, and the server **reclaims** the slot with the
single store `assignment = 0`, writing nothing else there before the
next publish. A zero length or any failed check fails the CALL
immediately as a protocol violation (after `done` no answer can still
come): the server gives up on the process (its connection is ended,
and a process the server started is killed) and holds the slot,
giving it no CALL, until that process is reaped. If the CALL
was given up, the server reads nothing and reclaims the slot.

**Server gives a CALL up** (in the request region its client left, or
its stream ended; in the worker region its run's deadline passed, or
it asked one query too many): it
stores `cancel = g` and the slot remains the process's. The CALL's
time limit (`sidecar_response_timeout_ms`) is counted per slot from
the publish and keeps counting after the give-up. When it runs out
the process is killed, and its slots return to the server when it is
reaped. A server started with `--sidecar` and no command kills nothing
and sees no reap: such a slot is quarantined, and comes back only if
its process stores `done = g` after all. Each new CALL goes to the
process with the least in hand: the slots it holds, given-up ones
included, and the requests between their two round trips, whose next
CALL goes to it.

**The region is fresh**: each start creates it exclusively and fills
it with zeros, and the server checks that all words of all slots are
0 right after zeroing, before any process is given the region's name.
From then on the words are memory a process can write, and the server
decides by its own record of each slot, never by reading one back.
Assignment numbers restart at 128; the server uses every multiple of
128 below 2^63, and stops at the publish after the last.

The models and checks behind this rule (every interleaving of one
slot, a worker's turns and stops among them, the rule as C11 threads
under ThreadSanitizer, litmus tests under RC11, the aarch64
instructions) are in `docs/internal/models/handoff/` and run by
`src/scripts/handoff_checks.sh`; the server's and the process's own
code, Zig and C, runs on threads under ThreadSanitizer in both regions
(`src/handoff_tsan_test.zig`, `packages/ts/native/test/`).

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
| failure | 0x01 | the sidecar ran the CALL and refused it (a handler threw, an assertion failed, a limit refused at the call, a CALL it could not read); `data` is the failure's class and the reason (below) | the failure page, "nothing was changed, trying again will not help", and nothing of the reason |
| route_declined | 0x02 | no handler's `route` accepted this request | the same response as an unknown URL |
| rerouted | 0x03 | the named operation's `route` declined and another's accepted; `data` is a `route_prefetch` result | the rendered page, after one more CALL |

With `failure`, `data` is `[class: u8][text]` (protocol 26):

| Class | Value | Means, in every language | Cause in the failure record (kind) |
|---|---|---|---|
| `threw` | 1 | handler code failed in any way but the SDK's assert: a throw of any type, a panic of any origin | `sidecar_failed` (application); a worker's run, `worker_failed` |
| `assertion` | 2 | the SDK's `assert` was not given true, caught or not; the text says where | `sidecar_assertion` (application) |
| `limit` | 3 | the SDK refused something at a call, a limit of the wire's (`reference-limits.md`); the text names the limit | `sidecar_limit` (limit) |
| `call_unreadable` | 4 | the SDK could not read the CALL, and ran no handler | `sidecar_call_unreadable` (protocol) |

The text is at most `failure_text_max` (1024) bytes after the class
byte, cut on a character; the server reads no more. A failure with no
class byte, or a byte that is no class, breaks the protocol: the
request fails, the sidecar's connection is closed and its process
killed. `packages/vectors/frames.json` holds a failure of each class.

A failure of any class costs the process nothing: it answers its next
CALL as if this one had not been. An adapter keeps no state from one
CALL to the next. An adapter that cannot vouch for its own state (a
panic outside a phase, an exception in its own loop) does not answer:
it ends its process, and the server fails the CALLs that process held
and starts another, as for any process that ends.

On a server started with `--failures-on-page` (what `tiger-web dev`
passes), an `assertion` stops the server: its record is written, its
failure page sent, then the server exits with code 3, and `dev` says
the record's text and starts it again at the next save. A worker's
`assertion` stops such a server too, once its record is written. On
any other server the request, or the run, fails, and the server goes
on.

The server writes the text to its own log (`sidecar failed:
.<operation> (<stage>): <reason>`), with unprintable bytes escaped, and
the class as the cause in the line that follows it (`given up: ...:
sidecar_assertion (application), ...`). That log is where an operator reads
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

A worker that the server gave up on (its timeout passed) may still be
running in the adapter. The server stores `cancel = g` and gives the
slot to no other run until the process stores `done = g` or is reaped.
Before handing a QUERY over, load `cancel`; when the run's function
returns stopped, finish with nothing
([Worker Dispatch](#worker-dispatch), "Stopping a run").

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

A handler's null is the only value written as null. A value the
language has for "not there" (`undefined`), and a float that is NaN,
which SQLite would store as NULL, are refused where the handler gives
them, the CALL answered as a failure that names the parameter.

A column's name the row does not have is a mistake too, never "no
value": where a language would read it as one (`undefined`), refuse it
where the handler reads it, naming the columns there are. The same for a
name the prefetch did not return.

## Function-Specific Payloads

### The operation's context: its time, who is asking, its seed, its order of dispatch

The args of every CALL of an operation (`route_prefetch`,
`handle_render`, `submitted_prefetch`) begin with its context, 92 bytes
(`operation_context_size`):

```
[now_ms: u64 BE]              — milliseconds since the Unix epoch, never 0
[visitor: 16 bytes LE]        — the browser's id; 0 for a submitted operation or a cron's run
[user: 16 bytes LE]           — the user signed in; 0 for nobody (always 0 when visitor is)
[seed: 32 bytes]              — the operation's randomness; never all zeros
[dispatch_page: 16 bytes LE]  — the page that called; 0 for none
[dispatch_order: u32 BE]      — the call's place among the page's calls, from 1; 0 for none
```

The server reads its clock once a tick and an operation takes that
reading when it starts. Every CALL of that operation carries the same
value: the two of a two-trip request agree, however long they are
apart. The adapter gives it to each function of the operation as
`now` (`req.now`, `ctx.now`); a handler uses it instead of
the system clock. The operation submitted for a worker's end is an
operation of its own, with its own time. Worker CALLs carry none.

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

`visitor` and `user` come from the request's signed cookie, `__Host-tiger_id`,
checked by the server once per request. A request without one, or
with one that does not verify, is a new visitor: the server makes an
id for it, the user is 0, and the response sets the cookie. The
adapter gives them to every function of a request as `visitor` and
`user`, 32 lowercase hex digits, with `user` null for 0; a submitted
operation and a cron's run are given null for both (nobody's browser is
asking). An adapter refuses as a failure a request CALL with visitor 0,
a submitted operation or cron with a visitor, and a user with no
visitor.
Prefetch parameters `{ "source": "visitor" }` and
`{ "source": "user" }` are these ids as text (the user's as NULL when
0), written by the server into the params of a 1-RT `handle_render`.

`seed` is the operation's randomness: 32 bytes, the HMAC of the
operation's reference under the server's secret key, taken when the
operation starts. Every CALL of the operation carries the same seed; a
submitted operation and a cron's run have their own. The adapter gives every
function of the operation `random` (`req.random`,
`ctx.random`), which draws values from the seed by name: `id(name)`,
`int(name, n)`, `bytes(name, n)`. The derivation is fixed, and an
adapter must implement it exactly and pass
`packages/vectors/random_vectors.json`
(`src/framework/handler_random.zig`,
`docs/internal/decision-handler-random.md`). A seed of all zeros is
refused as a failure. Worker CALLs carry none.

`dispatch_page` and `dispatch_order` are the order of dispatch (protocol
20): a request whose `Kissly-Request` header is `<page> <order>` (the
page as 32 lowercase hex digits, never zero; the order in decimal, 1 to
4,294,967,295, no leading zero) carries them in every CALL; a header
written any other way, or sent twice, makes the request invalid HTTP.
The order `0` (that one digit) is accepted and is no call: the engine's
own stream of a page and its reopenings send it, and the CALLs carry 0
for both. Both are 0 for a request without the header, a submitted operation, a
cron's run and a live page rendered again. The adapter gives every
function of the operation `dispatch` (`req.dispatch`, `ctx.dispatch`):
`{ page, order }`, the page as 32 lowercase hex digits, or null for 0.
An adapter refuses as a failure a page without an order or an order
without a page, and either with visitor 0.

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
  see the id and data that `route` returned (`ctx.data`: `{}` when it
  returned none, never the request body), exactly as they would after `route_prefetch`.

  The rows that follow were fetched before `route` ran, with
  parameters the server took from the request itself: the path's
  `:id`, fields of the raw body. `params` is what it used:

  ```
  [query_count: u8]
  per query: [param_count: u8][params: type tag + value, as in a row]
  ```

  Only `route` decides the id and data, so the adapter must work out
  the parameters the operation's queries call for from `route`'s
  result (the manifest lists them per operation, under `queries`) and
  compare them with `params`, byte for byte. If they differ, the rows
  are for the wrong parameters and must not reach `handle`: answer
  `rerouted` with this same operation's `route_prefetch` result. A
  field the data does not have (`undefined`) is not the NULL the server
  sent for it: the prefetch, run in its place, refuses the value, and
  the CALL fails. A field that is null is NULL. The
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
- **Absent.** `route` already ran in a `route_prefetch` CALL (2-RT),
  or there is no route: a cron's run, or an operation a worker
  submitted (after `submitted_prefetch`). `id` and `body` are final.
  With visitor 0 nothing is rendered: the adapter does not call
  `render`, and answers no page.

### handle_render RESULT data

```
[status_len: u16 BE]
[status: status_len bytes]    — status string (e.g., "ok", "not_found")
[session: u8]                 — 0=none, 1=sign in, 2=sign out
[user: 16 bytes LE]           — only after 1: the user to sign in as, never 0
[keep: u8]                    — 1: a refusal keeps its writes and dispatches; else 0
[write_count: u8]
[rows: ...]                   — write_count × { u8 kind (0 unstated, 1 exactly, 2 any), u32 BE rows }
[writes: ...]                 — write_count × { u16 sql_len, sql, u8 param_count, params }
[dispatch_count: u8]
[dispatches: ...]             — dispatch_count × { u8 name_len, name, u16 args_len, args }
[item_count: u8]              — 0 to items_max (16)
[items: ...]                  — item_count × { u8 kind, u32 BE len, len bytes }
                                kind: 1 html, 2 js, 3 signals, 4 append, 5 prepend, 6 before,
                                7 after (each: selector, LF, markup), 8 remove (selector)
```

Nothing follows the last item. The items are what `render` wrote on
`page`, one per call, in the order of the calls (`page.html` an html
item, `page.html(markup, { append: selector })` and its kin
`prepend`, `before` and `after` a placement of that kind,
`page.remove(selector)` a remove item, `page.run` a js item,
`page.sig` a signals item; protocol 23). A `render`
that writes nothing, or that returns a value (a string, a list, an
object, null, a number), fails its request, as a promise does: answer
`failure`. Never make a page of it (`[object Object]`, an empty
page). A `render` that is not
run (a cron's run, a submitted operation, visitor 0) answers no items.

Each item is valid UTF-8. An html item is markup with no control byte
but TAB, LF and CR. A js or signals item is one line of JSON with no
control byte and no `<` (written `\u003c`), nested at most
`json_depth_max` (16) deep, the item's own object counted: a js item is
`{"code":"...","values":{...}}`, each member once, its names written
without escapes; a signals item is an object of names to `true`,
`false`, a number or a string. An html item that is a whole document
(it begins, after whitespace, with `<!doctype` or `<html`, in any case)
is the only html item of its list. A placement is its selector, one
line feed, then its markup, held to html's rules; a remove item is its
selector alone. A selector is 1 to `selector_max` (256) bytes with no
control byte; what it says is the browser's to read. The markup of
html items and placements together is held to `page_max`. The server checks all of this
before any write is applied and refuses the answer whole, as a broken
protocol, when an item is not what it says.

What the server sends depends on who asked
(`docs/plans/client-travel.md`, sections 3 to 5):

- **The browser's engine** (a request with `Kissly-Request` and the
  server's own `Kissly-Build`): the list whole, as one `kissly` event,
  every item in its order and apart from the others. A page of the
  engine (a navigation of an operation the project lists among its
  engine's pages): the html items joined, the script of the answer
  appended (its js and signals items, the build and the list's sum,
  `live` for a live page) and the page's script policy in a header.
  A navigation's document is the page whole, with nothing yet to place
  into: an answer to one with a placement or a remove fails, nothing
  applied (cause `items_unplaceable`). A
  live page's stream: each render one `kissly` event, nothing sent when
  the list's sum is the last one's.
- **A navigation of a page that does not use the engine**: the html
  items joined in order, held to `page_max`. It cannot deliver a js,
  signals, placement or remove item: an answer with one fails before
  the commit, nothing applied (the failure page, which says the page
  needs its script; cause `items_undeliverable`), and the sidecar is
  kept.

The engine's answer is measured on the items before any write is
applied: one over the largest buffer the server answers from (131,072
bytes with its headers) is refused, nothing applied, and the browser is
told it failed; a live page's document must also fit as an event of its
stream. It is a broken protocol only when its html is over `page_max`,
which the adapter refuses at the call.

An engine request of another build, or of none, is told its page is out
of date before any route runs: no CALL is sent. One that no route takes
is told "This could not be done".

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
free). The handle of an operation a worker's run submitted (its
handle_render CALL has no visitor and is not a cron's) dispatches at
most `submitted_dispatches_max`: one with more is a violation. It is
never refused for room: the one it dispatches takes the place of the
run's dispatch, which its commit resolves.
An adapter should refuse the same at the handler's call, so that the
developer sees the limit where their code met it.

Each write's rows are what its handle said with `.expectRows`: kind 1
and the count, kind 2 for `"any"`, kind 0 when it said nothing (a plain
`INSERT`). The server compares a count of kind 1 with SQLite's count of
the rows the statement changed, in the transaction; a difference fails
the operation, nothing applied, like a write SQLite refuses (cause
`write_failed`, its text the count expected and the count found). A
kind past 2, or a count beside kind 0 or 2, breaks the protocol.

A status other than `ok` is a refusal, and a refusal changes nothing:
an answer that refuses with writes or dispatches and a keep byte of 0
fails, none of them applied (the failure page, "nothing was changed",
cause `refusal_unkept` in the failure record). The handle said its
refusal keeps them with `keep: true` beside its status; the keep byte
is then 1. A keep byte other than 0 or 1, or 1 beside `ok`, breaks the
protocol. The adapter sends what the handle returned, and the build
refuses the handle that can answer this (`write_before_refusal`).

The status is one the build read in the operation's handle: its
`statuses` in the manifest, `ok` always among them. Any other fails the
operation, nothing of the answer applied (cause `status_unknown`). An
adapter holds the handle to the same list before it runs the render:
for a status not on it, it renders nothing and sends the status alone,
with no session change, writes, dispatches or items, so that the server
records why. A handle that returns no status, or an empty one, has
failed: the adapter answers with the failure flag, never with `ok`.

The answer to a GET only reads: one with writes, dispatches or a session
change fails, nothing applied (cause `get_writes`). The adapter does not
know a request's method here, and sends what the handle answered.

The session part signs the browser in as a user or out. The server sets
the cookie only once the answer's writes have committed and the page is
sent (or the page that says the writes were saved but not shown), with
the same visitor and the new user (0 after a sign-out). A session byte
other than 0, 1 or 2, a sign-in as user 0, and any session change from a
submitted operation or a cron's run (which have no browser) are refused
as a broken protocol.

An answer that does not parse, or is over one of these limits, breaks
the protocol: after its request is answered the server closes the
sidecar's control socket and kills its process group (SIGKILL; a
server that started its sidecars, by the id the process paired with),
and its supervisor starts another (requests still waiting on it are told nothing was changed,
please try again). So an adapter must refuse at the call everything
the server would refuse here. These refusals do not close the
connection, because an adapter cannot always see them coming: a
dispatch naming no worker, a GET that writes, a status not on its list,
writes or dispatches from an operation that does not write, and an
answer to the engine whose html is within
`page_max` and does not fit once encoded (each line of it is a data line
of its own, 8 bytes more per line break). The same holds for a route result: one that does not parse
or whose declarations are over a limit closes the connection; a route
body over `body_max` does not. So does a `route_declined` or `rerouted`
answer to a CALL that carried no route.

### submitted_prefetch CALL args

A worker's run has ended, and the server submits an ordinary
operation for it: the operation the worker named, or the worker's
failure operation. This is the first of two trips, as `route_prefetch`
is for a request, with no route: run the operation's `prefetch` on the
id and data given (the body, as the handlers' `ctx.data`).

```
[context: 72 bytes]           — this operation's context (above): its own time and seed, visitor and user 0
[operation: u16 BE]           — the named or failure operation
[id: 16 bytes LE]             — the id the worker named, or the one that was dispatched
[body_len: u16 BE]
[body: body_len bytes]        — JSON: the data the worker named, or { worker, ended, data[, named] }
```

An adapter refuses an operation that no worker can submit (the
generated table's targets). For a failure operation the body is

```
{"worker":"<worker's name>","ended":"<threw|no_answer|operation_failed>","data":<the dispatched JSON>}
```

and, when `ended` is `operation_failed`, with what the run named before
the closing brace:

```
,"named":{"operation":"<its name>","id":"<32 hex>","data":<the JSON the worker gave>}
```

at most `worker_failure_body_max` (8,616) bytes. The server sizes a
project's message for it, whatever the project's `body_max`; both
JSON parts were checked to be JSON where they entered the server. The
same operation may be sent more than once (it did not commit, and was
not refused): an adapter does nothing differently.

The RESULT, with the success flag, is the declarations part of a
`route_prefetch` RESULT and nothing before it:

```
[query_count: u8]
[queries: ...]                — query_count × { mode:1, sql_len:2, sql, param_count:1, params }
[key_count: u8]
[keys: ...]                   — key_count × { key_len:1, key_bytes, mode:1 }
```

A query of mode 0 (`db.query`) is for one row: when the server finds a
second, the operation fails and its handle is not called, here and
after a `route_prefetch` (cause `query_several_rows` in the failure
record, naming the query by its key).

With the failure flag, a text for the server's log: the operation did
not commit. `route_declined` and `rerouted` break the protocol here.
The server runs the queries and sends `handle_render` with no route
section and visitor 0: run `handle`, not `render`. Its RESULT is a
`handle_render` RESULT with no page; its dispatches are taken as any
handle's.

Until protocol 16 this function index (6) was `worker_completion`,
which ran a worker's own `handle` with the worker's outcome. It is
gone with that `handle`.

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

The worker SHM uses the frames, the slot layout and rule H of the
request SHM (above). Only worker processes (READY `role` 2) poll it.
A run is one hand-off: the server publishes its CALL under an
assignment `g`, the process holds the slot until it stores `done = g`,
and in between the two sides take turns for the run's queries.
Differences:

- **Slot count**: `max_in_flight_workers` (default 16), read from the
  region header; an adapter refuses more.
- **CALL**: server sends worker function name + args (the id and the
  body the handler dispatched).
- **One run per process.** The server gives a worker process a CALL
  only when it runs none, so at most one slot is assigned to a process
  at a time. A process that takes a second while it runs one has met a
  broken server: it exits.
- **Turns.** Inside a run the slot passes back and forth by two more
  words, each compared for equality alone. The run's k-th QUERY (k
  from 1) is the exchange `g + k`, and `g + 1` to `g + 65` never meet
  another assignment's (the step is 128).
- **RESULT**: ends the run: written in `response`, then `done = g`.
- **Maximum QUERY round-trips**: 64 per run (`worker_queries_max`).
  The 65th is answered as a query that could not run, the database is
  not asked, and the run has failed and is stopped: whatever it sends
  after that is not read.
- **A second row** of a single-row QUERY (mode 0) fails it: it is
  answered as a query that could not run, as a prefetch's would be.

**A worker's query** (`k` counts from 1). One QUERY of a run stands at
a time: the k-th is handed over only as the first, or once the
(k-1)-th's answer has been taken. A worker that starts several queries
at once has them handed over one after another, in the order it asked
them (the TypeScript adapter queues them; its native code refuses a
QUERY out of turn).

1. The process loads `cancel`. If it is `g`, the query is refused
   ("stopped"), and nothing is stored.
2. It writes the QUERY into `response`, sets `response_len` and
   `response_crc`, and stores `turn = g + k`. The turn is the server's:
   it neither writes nor reads the areas until it is handed back. Nor
   does it finish while the QUERY stands, unless the run was stopped:
   a function that returns before its query's answer finishes once the
   answer comes, and a query it asked after that one is refused.
3. It waits, loading `cancel` and `reply`. `cancel == g`: the query is
   refused ("stopped"). `reply == g + k`: it copies `request_len` bytes
   of `request` into memory of its own and checks the length, the CRC,
   the tag QUERY_RESULT, the run's request id and the query's id on the
   copy; the rows are read from the copy. The turn is its own again.

**The server, on a run whose process has not stored `done`**: it loads
`turn`. Equal to `g + k` for the next `k` it expects, it copies the
QUERY out of `response`, checks it on the copy, runs it, writes the
QUERY_RESULT into `request` with its length and CRC, and stores
`reply = g + k`, last. A turn handed over with no QUERY of the run in
`response` (its length, CRC, tag, request id or payload wrong) is not
answered: the run fails at once, and is stopped.

### Worker QUERY sequence diagram

```
Server                              Worker process (worker slot N)
  │                                    │
  ├─── CALL ──────────────────────────►│  server: request, len, CRC, owner = W,
  │                                    │  assignment = g
  │                                    │  process: assignment, owner, assignment
  │                                    │  again: its own; copies, checks; runs
  │                                    │
  │                                    │  worker calls db.query(sql, params)
  │◄── QUERY ─────────────────────────┤  process: cancel is not g; response,
  │                                    │  len, CRC; turn = g + 1
  │    server loads turn g + 1         │
  │    copies, checks, runs the SQL    │
  │                                    │
  ├─── QUERY_RESULT ──────────────────►│  server: request, len, CRC; reply = g + 1
  │                                    │  process loads reply g + 1: copies,
  │                                    │  checks, reads its rows
  │                                    │
  │                                    │  (repeat: g + 2, g + 3, ...)
  │                                    │
  │                                    │  worker function returns
  │◄── RESULT ────────────────────────┤  process: response, len, CRC; done = g
  │                                    │
  │    server loads done g: copies,    │
  │    checks, the run has ended;      │
  │    assignment = 0                  │
```

When a process ends with a worker running, the run ends `no_answer`
and the server submits the worker's failure operation. The worker is
not given to another process, and the slot is given to no other run
until that process is reaped. A process that stored `done = g` before
it ended finished its run: its RESULT is read and the run ends as it
answered, and the slot is free at once.

**Stopping a run.** At a run's deadline, or when it asks one query
too many, the server stores `cancel = g`, one store. That is the
signal: the adapter aborts the run's `AbortSignal` (`ctx.signal`) and
refuses its queries, a QUERY standing among them, whose wait ends on
`cancel`. There is no timer in the adapter and no timeout on the wire.
When the function has returned, the adapter finishes with nothing
(`response_len` 0, its CRC, `done = g`); a process that saw `reply`
before `cancel` and finished with its RESULT has that RESULT go
unread all the same. A process that took the CALL only after the stop
finishes with nothing as it takes it, and runs nothing. From the stop on the server
reads `done` alone: nothing in `response` is read, and `done == g`
frees the slot and the process. If `done` does not come within
`worker_stop_grace_ms` (the same 5 seconds as a request's time limit),
the server kills the process and starts another; the slot comes back
at its reap. Until one of the two, the slot is given to no other run
and the process to no other worker.

What is stored, and in what order, decides everything: the adapter
never stores `assignment`, `owner`, `cancel` or `reply`, stores `turn`
only for the k it is on, and stores `done` once, last.

### Worker CALL args

```
[tag: 0x10]
[request_id: u64 BE]
[name_len: u16 BE]
[name: bytes]                 — worker function name (e.g., "charge_payment")
[args: remaining bytes]       — as dispatched: [id: 16 bytes LE][body: JSON]
```

The worker function is given the id and the parsed data (`ctx.id`,
`ctx.data`) and the run's `AbortSignal` (`ctx.signal`). No time: a
worker runs outside any operation, and its CALL is not one.

### Worker RESULT data

After the RESULT's tag and request id:

```
success  [flag: 0x00][operation: u16 BE]
         operation == 0: nothing follows. The run named no operation.
         operation != 0: [id: 16 bytes LE][data: JSON, 2 to worker_result_max bytes]
failure  [flag: 0x01][class: u8][text: 0 to worker_result_max bytes]
```

`operation` is the value of the operation the worker named with
`action.x(id, data)`, as a CALL carries one. The server checks that
it names an operation and one this worker's source names; a RESULT
that fails either check, or does not parse (bytes after operation 0,
data under 2 bytes or over the limit, a flag that is neither), fails
the run as `threw`, with the cause `answer_violation`. With the failure
flag, `data` is the failure's class (as a request's: `threw`,
`assertion`, `limit`, `call_unreadable`), then an error text for the
server's log: the worker threw, an assertion failed, the adapter
refused a limit or what the worker did (a second `operation` call, a
throw after one, a returned value). The class goes into the failure
record; the failure operation is told `ended: "threw"` for each. The
process takes its next run. `route_declined` and `rerouted` break
the protocol. `packages/vectors/worker_result_vectors.json` holds
frames and their meaning for testing an implementation.

### Dispatch serialization (in handle_render RESULT)

When a handler calls `worker.xxx(id, data)`, the dispatch is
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
handle_render CALL's `id`. The worker receives it, and so does its
failure operation, whatever the run ended with.

The server refuses the whole RESULT (the client gets the failure page
saying trying again will not help, no write is
applied, nothing is logged) when the section is not exactly this:

- more than 4 dispatches;
- a name that is empty or longer than 64 bytes, or args longer than
  4096 bytes or shorter than the 16 bytes of the id;
- an entry that is cut short;
- a name that is not one of the project's workers (an operation with a
  `[worker]` phase).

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
| `protocol_version` | 26 | Sent in READY; the server refuses any other |
| `ready_frame_size` | 48 | READY payload, its `role` last |
| `operation_context_size` | 92 | The operation's time, visitor, user, seed and order of dispatch that begin the args of route_prefetch, handle_render and submitted_prefetch |
| `session_user_size` | 16 | The user a handle answer's sign-in names |
| `pipeline_slots_max` | 8 (default) | Request SHM slot count |
| `max_in_flight_workers` | 16 | Worker SHM slot count |
| `worker_processes_max` | 16 | Max worker processes ready at once |
| `worker_stop_grace_ms` | 5000 | After a run's deadline, how long its process has to answer before it is killed |
| `worker_queries_max` | 64 | Max QUERY round-trips per worker |
| `worker_name_max` | 64 | Max worker function name length |
| `dispatches_per_handle_max` | 4 | Max dispatches in one RESULT |
| `submitted_dispatches_max` | 1 | Max dispatches in the RESULT of an operation a worker's run submitted (the one it named, or its failure operation): it takes that run's place |
| `worker_args_max` | 4096 | Max dispatch args: the 16-byte id and the JSON body |
| `worker_result_max` | 4096 | Max data of the operation a worker names (JSON) |
| `worker_failure_body_max` | 8616 | Max body of a failure operation: the dispatched JSON, the worker's name, what its run named and the envelopes |
| `sql_max` | 4096 | Max SQL of one statement, at least 1 byte: a write, a prefetch query, a worker query |
| `parameters_max` | 255 | Max parameters of one statement |
| `writes_max` | 21 | Max writes in one handle answer |
| `queries_max` | 16 | Max queries a prefetch declares |
| `declarations_max` | 131072 (128 KiB) | Max encoded queries and keys of a route_prefetch RESULT |
| `cell_value_max` | 65535 | Max text or blob value, in a row or a parameter |
| `columns_max` | 32 | Max columns of a row set |
| `column_name_max` | 128 | Max column name length |
| `body_max_default` | 4096 | A route body's limit unless the project sets `body_max` (1,024 to 65,535) in `.tigerweb` |
| `items_max` | 16 | Max items of a render's list in one handle answer |
| `json_depth_max` | 16 | Max nesting of a js or signals item, its own object counted |
| `selector_max` | 256 | Max selector of a placement or a remove item, in bytes |
| `page_max` | 130320 | Max page of a response: the page of one line every form of answer carries from a large buffer (a full page 130,560, the engine's event 130,618, its live document 130,320); over a connection's own buffer it borrows a large one, refused when none is free. A page of many lines, or a live page's over a stream's event, can still be refused as the render's failure |

These limits come from `packages/vectors` (the TypeScript SDK reads
them from its generated `protocol_generated.ts`): take them from there,
not from this table.

## Implementing an Adapter

An adapter must:

1. **Open SHM regions**: POSIX `shm_open` of the name given (`SHM`,
   `/tiger-{port}`) + `mmap`; the request region twice, its request
   areas read-only from a read-only descriptor (SHM Region Layout).
   Read `slot_count` and `frame_max` from the region header.
2. **Poll request slots** under rule H: take each assignment as the
   steps above say, run the CALL from your own copy, write the RESULT
   and store `done = g` as the very last step. An assignment you do
   not run still gets `done`, with no answer.
3. **Handle three CALL types**:
   - `handle_render` (name = "handle_render") — run `handle` and
     `render`; first run `route` when the CALL carries a route section.
   - `route_prefetch` (name = "route_prefetch") — 2-RT first half: try
     each route in the table, answer `route_declined` if none accepts.
     A route whose id is not one has not accepted (see
     [handle_render CALL args](#handle_render-call-args)).
   - `submitted_prefetch` (name = "submitted_prefetch") — the first
     trip of an operation a worker submitted: run its `prefetch`.
4. **Poll worker slots, in a worker process** (`TIGERWEB_ROLE=worker`): same
   protocol, different region, one run at a time. Worker CALLs name
   the worker function. A run's queries take turns in its slot
   (`turn`, `reply`); the RESULT names the operation, and a stopped
   run (`cancel = g`) finishes with nothing.
5. **Signal readiness**: connect to the control socket and send READY
   (see [READY handshake](#ready-handshake)). Keep the socket open:
   the server treats its close as the sidecar dying.
6. **Exit when the control socket closes.** The server is gone or has
   refused the READY, and nothing more will arrive. A sidecar that
   stays keeps polling the shared memory of a server that no longer
   exists. Whoever started it starts another.

An adapter is checked against the vectors the server writes
(`zig build vectors` writes them again; `ci -- scan` fails when a
committed one is stale), each read by the server's own code:

| File | What it holds |
|---|---|
| `frames.json` | Every CALL kind and answer kind, READY too, as hex and field by field (place, size, encoding, value), and the byte order of every field (`byte_order`) |
| `transport_vectors.json` | Rule H step by step, both regions: the server's words to store, the words and outcome a process must end each of its steps with |
| `param_vectors.json` | How each kind of value becomes a parameter; what the server binds from each source of a one-trip prefetch; a list as one parameter and what `json_each` reads of it |
| `json_vectors.json` | JSON documents taken or refused in each field (a js or signals item, a dispatch's body, a worker's named data), and how a string is written in an item; and 512 documents the server's seeded PRNG made near its readers' edges, with its verdict on each in each field |
| `shm_layout.json`, `primitives.json` | The regions' layout and the rule's numbers; tags, flags and limits |
