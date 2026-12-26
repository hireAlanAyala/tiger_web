# When something fails

When a request fails, your user sees the framework's failure page. It
says only what is known: that nothing was changed, that it failed, or
that it was saved and cannot be shown. It never shows why. The why is
kept for you, under a reference the page shows.

Under `tiger-web dev` the page shows you the why as well: what your
handler threw, and the two commands that read and replay it (below,
"In development, the page shows the record"). A server you deploy
never does.

## The reference

Every failure page ends with a line like this:

```
Reference: 3f9a0c51d27e4b8890a1c6d2e5f70b13
```

It is 32 hex digits, random, and different for every request. It tells
nothing about your application to whoever reads it, so a user can send
it to you, and you look it up.

## In development, the page shows the record

Under `tiger-web dev`, the failure page shows the failure's record
under its message. A handler that throws gives a page like this:

```
This could not be done

Nothing was changed. Trying again will not help.

Reference: 3f9a0c51d27e4b8890a1c6d2e5f70b13

For the developer. This server was started with --failures-on-page
(tiger-web dev starts it so): its failure pages show their record.
Without it, a page ends above.

action     .create_order
stage      handle_pending
cause      sidecar_failed (application)
applied    nothing
call took  under 10 ms
error      [handle] .create_order: card number missing

Read it in full, then run it again, from the directory the server was
started in:

tiger-web failures tiger_web.db 3f9a0c51d27e4b8890a1c6d2e5f70b13
tiger-web replay tiger_web.db 3f9a0c51d27e4b8890a1c6d2e5f70b13
```

Copy a command and run it in your project's directory: the first
shows everything the record holds, the second runs your handlers again
on the request (below, "Replay"). When the page's script made the
request, the page shows the same in its failure notice.

What the page says beside the record:

- A request that failed before it held a place in the server (no
  sidecar was ready, or every place was busy) has no record and no
  reference. The page says so.
- A record that could not be kept says why: more than 8 failures in
  one tick, a write that failed, or no room on the disk when the server
  started.
- A record replay cannot run says why: no request was sent to your
  handlers, or its inputs were not kept.

Your handler's error text is shown as text, whatever it holds: HTML in
it is not markup, and a line break in it cannot end the event a page's script is answered
with.

Only a server started with `--failures-on-page` does this, and only
`dev` passes it. A server you deploy with `tiger-web start` says only
what is known and the reference: what your handler threw can hold
anything your code put in it, and your users read that page.

## The server's log

Every line the server writes about a failed action begins with its
reference. Each failure has one summary line:

```
ref=3f9a0c51d27e4b8890a1c6d2e5f70b13: given up: request .create_order at handle_pending: sidecar_failed (application), nothing_applied
```

It names the action, the step it was in, the cause and what the user
was told. When your handler threw, a line before it holds what it threw.
A worker's run that failed has a line of its own, with its dispatch
and why:

```
ref=8c04...: worker failed: .charge_order (dispatch op=412 index=0, worker_failed): card declined
```

The cause's word in brackets says whose problem it is:

| Word | Meaning |
|---|---|
| `application` | Your code: a handler threw, or a query or write it gave failed |
| `limit` | A framework limit your code reached: a page or result too large, a worker past its timeout |
| `infrastructure` | The server or the machine: no sidecar, no answer in time, no room, a process that ended |
| `protocol` | An answer no correct sidecar gives: a bug in the SDK, not in your code |

When your handlers' SDK answered with a failure, the cause says what
kind it was. The SDK tells the server, with every failure, which of
four it is; `tiger-web failures` shows it as `class`:

| Cause | Class | What happened |
|---|---|---|
| `sidecar_failed` (a worker's run: `worker_failed`) | `threw` | Your code threw, whatever it threw |
| `sidecar_assertion` | `assertion` | An `assert` in your code was not given `true`, caught or not. Its text says where |
| `sidecar_limit` | `limit` | Your code passed a limit at the call that passed it: a 22nd write, a page too large, data past what a worker may name. Its text names the limit (`reference-limits.md`) |
| `sidecar_call_unreadable` | `call_unreadable` | The SDK could not read what the server sent it, and ran none of your code: a bug in the SDK or the server |

None of them costs your handlers' process: it takes the next request
as if this one had not failed. A record written before protocol 26 has
no class: `failures` says so, and its `sidecar_failed` was any of them.

Under `tiger-web dev` an assertion stops the server, so that it is not
missed: its record is written, the failure page is sent, then the
server exits, and `dev` prints the record's text (where the assertion
is) and starts the server again when you next save a file. A worker's
assertion stops it too. A server you deploy never stops for one: the
request fails, as for a throw.

A write the database refused (a `CHECK` or `UNIQUE` constraint, SQL it
cannot run) is `write_failed`, the application's. Its record says what
the database said, which write it was and its SQL:

```
CHECK constraint failed: product_inventory_not_negative, in write 1: UPDATE products SET inventory = inventory - ?2 WHERE id = ?1
```

A `db.query` that finds a second row is `query_several_rows`, the
application's too: its record names the query and its SQL
([Prefetch](prefetch.md)). SQL that asks for the current time is
`query_failed` or `write_failed`, and its record says to pass `ctx.now`.

So are the answers a handle may not give. The build refuses each where
it can read it in your code, and the server refuses it when it comes all
the same, nothing of it saved:

| What the handle did | The build says | At run time |
|---|---|---|
| Ended without a status, or returned an empty one | `handle_return_missing` | `sidecar_failed`: "handle returned nothing" |
| Returned a status the build did not read in it | `status_not_literal` | `status_unknown`; the render is not run |
| Wrote, dispatched a worker or changed the session for a GET | `get_writes` | `get_writes`; use POST |

Nothing of the request was saved. Which rules belong in your schema,
and which in your handlers: [Where a rule goes](where-a-rule-goes.md).

### When the server itself stops

A bug in the server, or a Zig handler that panics, ends the server: it
goes no further with a state it cannot trust. What a transaction had
committed is saved; the one it was in is not. Its last words are on its
standard error, not in the failure record:

```
thread 7139 panic: reached unreachable code
stack: 0x12cac64 0x13081cc 0x1258880 ...
src/app.zig:528:54: 0x13081cb in commit_dispatch (tiger-web)
...
```

Keep them: they are what a report needs. It ends within 5 seconds, by
SIGABRT, even when nobody reads what it writes; on a slow machine the end
of the lines may be cut, and the addresses after `stack:` never are. Until
then it holds its port and its database, so run it under something that
starts it again when it has ended (systemd's `Restart=always`, a
container's restart policy).

## The failure record: `tiger-web failures`

The server also keeps each failure in a file beside the database,
`app.db.failures`. List what it holds, newest first:

```
tiger-web failures app.db
```

Each line is the time (UTC), the reference, the cause's kind and cause,
the action, what kind of work it was (a request, a worker's run, an
action a worker submitted, a cron, a live page's update), what the user was told, and
how long its call to your handlers took:

```
2026-12-12T09:14:03.512Z  3f9a0c51d27e4b8890a1c6d2e5f70b13  application  sidecar_failed  .create_order(4)  request  failed  under 10 ms
```

### How long a call took

Each record says how long the server waited for your handlers: from
the moment it sent them the request to the moment their answer
arrived, or the moment it gave up (5 seconds for a request, a worker's
own timeout). It is counted in the server's ticks of 10 ms, so it reads
`under 10 ms`, or `about 30 ms (3 ticks)`, each give or take a tick. A
request your handlers never got (one that failed before it was sent)
says `no call`. A worker's run is timed from its start to its answer,
or to its deadline or its process's end.

It is the time your sidecar process took to answer, as the server saw
it: the trip through shared memory, the wait for the process to pick
the request up, and your `route`, `prefetch`, `handle` and `render`,
with whatever else that process was doing. It is not your handler's
CPU time, and it is not the request's whole time in the server: the
queries the server ran for it, its commit and any wait for its turn
are outside it. A request of two trips has a record per trip, each
with its own.

Show a reference's records in full, by the reference or its first 8 or
more digits:

```
tiger-web failures app.db 3f9a0c51
```

You get every field the server knows (`call took` among them), what
your handler threw, and,
when the record kept them, the request your handler was given (its
action, id, time, visitor, user, the request's body or the
action's data, and the rows of each query)
and the size of what came back. The kept request holds the action's
random seed too, so it gives back every value `ctx.random` drew: keep
these files as you would those values.

`--raw` writes the exact bytes of the request and its answer to the
standard output, for a tool of your own:

```
tiger-web failures --raw app.db 3f9a0c51 > failure.bin
```

A request that took two trips to your sidecar (its `route` and
`prefetch` first, then `handle` and `render`) has a request per trip,
numbered 1 and 2. When a reference has more than one record, `--raw`
asks which: `--call=2` picks the second trip's. `--call` also narrows
what is shown.

The command only reads. Run it while the server runs, or on a copy.

What is recorded: a request answered with the failure page, a live
page that could not be sent or updated, a worker's run that failed
(once per run), an action a worker submitted (the one it named, or
its failure action) that did not commit, a dispatch the server
found unfinished at a start (cause `worker_server_restarted`: its
worker was not run again, and its failure action runs with
`no_answer`), and a cron's run that failed. A worker or cron put off
because the server had no room is not a failure, and is not recorded.
A worker's run that named an action the worker does not name is
`answer_violation`, a protocol cause: the SDK should have refused it.

## The flags

| Flag | What it does |
|---|---|
| `--failures=<N>` | Keep the newest N records, 256 by default, at most 16,384. `--failures=0` keeps no file |
| `--failures-inputs` | Keep, with each failure, the request your handler was given and what it answered. Off by default in production: it puts your users' data (bodies, rows) in the file |
| `--failures-calls` | Keep every request your handlers were given and what they answered, not only failures, in the same file. Implies `--failures-inputs`. For development: `dev` passes it |
| `--failures-on-page` | Show each failure's record on its failure page, with what your handler threw and the commands to read and replay it. For development only: `dev` passes it, no other flag turns it on, and never start a server your users reach with it |

The server reserves the file's whole size on the disk when it starts
(132 MiB for 256 records), so a disk too full for it shows then, not
when a failure needs recording. If the room is not there, the server
says so in one warning and runs on; records may then be lost when the
disk fills. With `--failures-calls` (`dev`) the file is not reserved:
it takes disk only as records are written, a failure without inputs 4
KiB, one with inputs at most 516 KiB. When the file is full, the
oldest record is written over.

A file that is not of this server's shape (another version, or another
`--failures`) is moved aside to `app.db.failures.aside-...`, never
deleted. `tiger-web failures app.db.failures.aside-...` reads it.

## What `tiger-web dev` keeps

`dev` passes `--failures-calls`, `--failures=4096` and
`--failures-on-page`: on your machine, every request your handlers were
given and what they answered is kept, whether it failed or not, and a
failure's page shows its record. A record that did not fail says `answered`
where a failure says what the user was told, and has no cause. Its
file is beside the development database, `tiger_web.db.failures`.

These are what `tiger-web replay`, below, runs again.

The listing shows failures only, as in production. Add `--calls` to
list the rest too, each marked `call 1` or `call 2` (which trip):

```
tiger-web failures --calls tiger_web.db
```

Successes share the file with failures, so a busy session writes over
an old failure sooner: 4,096 records are minutes to hours of clicking,
seconds of a load test. The file stays small on disk all the same:
each record takes 4 KiB and the size of its request and answer.

`tiger-web failures` is a command of your project's server. It needs
no `tiger-web build`: in a project only run with `dev`, it reads with
the server `dev` built, so this works as it is:

```
tiger-web failures tiger_web.db
```

## Replay: run your handlers again on a recorded request

`tiger-web replay` gives a recorded request to your handlers as they
are now, shows what they print, and says whether they answer what they
answered then:

```
tiger-web replay tiger_web.db 3f9a0c51
```

It runs your handlers in a node process of their own, through the same
code the sidecar answers with, with the same guard against the clock,
randomness and the outside. It opens no database: what your queries
returned is in the record. It applies nothing, runs no worker and sends
nothing. You can run it while `dev` runs.

What it prints, for each trip of the request (a request that took two
trips has two, replayed in order; `--call=2` replays only the second):

- what is replayed: the reference and trip, when it was recorded,
  whether it failed and why, and the request your handler was given;
- between two marker lines, what your handlers print;
- when a handler throws, what it threw, with its whole stack, pointing
  at your source;
- the verdict.

The verdict is one of these:

```
same: the answer is the recorded one, byte for byte (131 bytes).
```

```
same: it fails as it did when recorded, with the same text.
```

```
different: the answer is not the recorded one.
  page differs from line 1, column 9
    recorded      <p>seen=2</p>
    now           <p>seen=1</p>
The handlers are the ones recorded: a handler depends on something it was not
given: state kept at the top of a module, the environment, a file it reads.
```

Replay knows whether your code changed since the request was
recorded. When it starts, each sidecar process takes a fingerprint of
the code it runs: your handlers and the files of your project they
import, your lockfile, and the SDK. Each record keeps the fingerprint
of the process that answered, and replay's own process takes one the
same way. The `handlers` line near the top of the output shows both
(`9f3a51c0e2d4 recorded, 9f3a51c0e2d4 now (the same)`), and the
verdict of a difference says which case it is:

- **The same code:** the handlers are the ones recorded, so the
  difference comes from something a handler read that the request did
  not give it. That is a bug to fix.
- **Changed code:** `The handlers have changed since this was
  recorded`. The difference may be your edit. Replay still runs it.
- **Unknown:** the record does not say which handlers answered it (it
  was not answered by a sidecar, or it is older than the fingerprint).
  Replay says both reasons are possible.

The fingerprint does not see a file a handler reads at run time, the
environment, a package changed in `node_modules` without a lockfile
change, or an import whose path is computed or goes through a
`tsconfig` alias. `tiger-web failures app.db <reference>` shows it as
`handlers`.

A difference is shown by what it is: the status, each write, each
worker dispatched, the session (sign in, sign out), and the page from
where it first differs. When a request failed after your handlers
answered (a write SQLite refused, say), replay says the handlers
answer as they did and that the failure came after, in the server:
replay runs no SQL, so that part is not run again.

The exit code is 0 when every trip gave its recorded answer, 1 when
one did not, and 2 when the replay was refused or your handlers'
process could not start or answer. A script or a test can rely on it.

### Debugging a failure, step by step

1. Under `dev` the page shows what your handler threw and the two
   commands below, with the database and reference filled in. A page
   from a server you deployed shows a reference: `tiger-web failures
   tiger_web.db` lists the failures, newest first.
2. Read it: `tiger-web failures tiger_web.db 3f9a0c51` shows what your
   handler was given and what it threw.
3. Replay it: `tiger-web replay tiger_web.db 3f9a0c51`. It fails again,
   with its stack.
4. Add a `console.log` or an assertion to the handler, and replay again.
   No request, no browser, no restart: the same input every time.
5. Attach a debugger. Replay runs your handlers with `node`, which reads
   `NODE_OPTIONS`:

   ```
   NODE_OPTIONS=--inspect-brk tiger-web replay tiger_web.db 3f9a0c51
   ```

   Node waits for a debugger before it runs anything: open
   `chrome://inspect`, or attach your editor's, and set a breakpoint in
   the handler. Replay waits as long as the debugger holds it.
6. Fix the handler and replay: the verdict is now `different`, which is
   what you want. The new page or status is shown beside the old.

### Keeping a record: `--export`

The ring is written over as new requests come. To keep a record, for
a bug report or a test, copy it to a file of its own:

```
tiger-web failures --export=bug.failures tiger_web.db 3f9a0c51
tiger-web replay bug.failures
```

The file is the failure record's own format, holding only that
reference's records (`--call=<n>` takes one trip), each with its
checksum, so it is read and replayed as the database's file is, and a
damaged copy is refused. A file of one reference needs no reference
on the command line. It holds the request's data, its users' data in
production: keep it as you would that. `--raw` is different: it writes
the bare bytes of one trip, for a tool of your own, with nothing to
check them by or to say what they were recorded with, so replay does
not read them.

### Editing a request and running it: a CALL as text

A record holds what your handlers were given, exactly. To try a
different input (another body, a row your query did not return, a time
or a user), write it as text, edit it, and run it:

```
tiger-web failures --export=lamp.json tiger_web.db b629f562
tiger-web replay lamp.json
```

A name ending in `.json` writes one trip as text (`--call=<n>` picks it
when the request took two), with the answer your handlers gave it when
the record holds one, and which handlers gave it: the file says what
was sent and what came back. Like the record, it holds the request's
data and the page your handlers made, its users' data in production:
clean it before you share it or keep it as a test.

Replay of a `.json` file reads the text as it reads anything from
outside, encodes it with the code the server sends its requests with,
and gives it to your handlers through the same code as a live request.
It shows the request, what your handlers print, and their answer
decoded: the status, each write with its SQL and parameters, each
worker dispatched, the session change, and the page in full. A handler
that throws shows what it threw and its stack.

When the text carries an answer, replay then compares the answer now
with it, byte for byte, as it compares a record's, and gives the same
verdicts: `same`, `same: it fails as the text's answer did`, or
`different` with what differs and whether your handlers changed since
they gave it. Unedited, a text gives its answer; edited, it usually
does not, and the difference is what your edit changed. A text with no
answer (one you write yourself, or one whose request timed out) has
nothing to compare: it is run and shown.

The exit code is 0 when the answer is the text's (with no answer to
compare: when your handlers answered), 1 when it is not (with none: when
they refused the request, a handler threw or the SDK's limits refused
its answer), and 2 when the file was refused or your handlers could not
start.

#### A worked example: the example shop

A product sent with its closing brace missing fails. The page says
`Reference: b629f5621b44fb61232b155b37d1a7ca`, and `tiger-web failures
tiger_web.db` lists it:

```
2026-12-13T00:03:00.077Z  b629f5621b44fb61232b155b37d1a7ca  application  sidecar_failed  .create_product(1)  request  failed  under 10 ms
```

Write it as text:

```
tiger-web failures --export=lamp.json tiger_web.db b629f562
```

```json
{
  "tiger_web_call": 3,
  "kind": "handle_render",
  "request_id": 2,
  "operation": "create_product",
  "id": "00000000000000000000000000000000",
  "context": {
    "time_ms": 1797120180077,
    "time": "2026-12-13T00:03:00.077Z",
    "visitor": "4276b598cce9120cbf29db6a37366e35",
    "user": null,
    "seed": "572ea4226c88c5a05d27e57f8f791ddda69469beb30e849a77246a2960346ec7",
    "dispatch": null
  },
  "route": {
    "method": "POST",
    "path": "/products",
    "params": [
      ["0123456789abcdef0123456789abcdef"]
    ]
  },
  "body_text": "{\"id\":\"0123456789abcdef0123456789abcdef\",\"name\":\"Lamp\",\"price_cents\":1999,\"inventory\":5",
  "rows": [
    {
      "key": "existing",
      "columns": ["id"],
      "rows": []
    }
  ],
  "answer": {
    "handlers": "9f3a51c0e2d4a0b1c2d3e4f5a6b7c8d9",
    "hex": "1100000000000000020100..."
  }
}
```

(The answer's `hex` is cut short here.) Run it, and it fails again, with
the stack, as it did:

```
--- the handlers' output ---
[route] .create_product: Expected ',' or '}' after property value in JSON at position 87 (line 1 column 88)
    at JSON.parse (<anonymous>)
    at route (handlers/create_product.ts:6:23)
    ...
--- end of the handlers' output ---
answer flag       failure
...
same: it fails as the text's answer did, with the same text.
```

The body was not JSON, so the text holds it as `body_text`. Replace that
line with the body you meant, as JSON:

```json
  "body": {"id":"0123456789abcdef0123456789abcdef","name":"Lamp","price_cents":1999,"inventory":5},
```

and run it again:

```
tiger-web replay lamp.json
```

```
answer flag       success
answer status     "ok"
answer session    none
answer writes     1
answer write 1    "INSERT INTO products (id, name, description, price_cents, inventory, version, active) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)" ("0123456789abcdef0123456789abcdef", "Lamp", "", 1999, 5, 1, 1)
answer dispatches 0
answer items      1
answer item 1     html 0 bytes
different: the answer is not the text's.
  flag
    recorded      failure
    now           success
...
```

The answer is no longer the one the text carries, the failure, so
replay says `different` and exits 1: that is your edit. Nothing was
written: replay runs no SQL. To see what the handler does
when the product exists, give its query a row:

```json
      "rows": [
        ["0123456789abcdef0123456789abcdef"]
      ]
```

```
answer status     "version_conflict"
answer writes     0
--- the page (47 bytes) ---
<div class="error">Product already exists</div>
--- end of the page ---
```

To step through it, attach a debugger as for any replay:

```
NODE_OPTIONS=--inspect-brk tiger-web replay lamp.json
```

#### The shape of the text

| Field | What it is |
|---|---|
| `tiger_web_call` | The text's version: `3`. A text of version `2`, written before texts carried an answer, is read as it was |
| `kind` | `route_prefetch` (the first trip of a request of two: `route` and `prefetch`), `handle_render` (`handle` and `render`, and `route` first when it carries the request), or `submitted_prefetch` (the first trip of an action a worker submitted: its `prefetch`) |
| `request_id` | The trip's number on the wire. Optional: 1 when left out |
| `operation` | The action's name. Not in a `route_prefetch`: its `route` decides |
| `id` | The action's id, 32 hex digits |
| `context.time_ms`, `context.time` | The action's time, in milliseconds and as `2026-12-13T00:03:00.077Z` (UTC). Give either, or both alike |
| `context.visitor`, `context.user` | Who is asking, 32 hex digits, or `null`. A request has a visitor; a cron's run and an action a worker submitted have neither. One action can be both a request and a submitted one: the visitor tells which |
| `context.seed` | The seed of the handlers' `random`, 64 hex digits |
| `context.dispatch` | The order of dispatch a call from the page stated (`ctx.dispatch`): `{"page": <32 hex digits>, "order": <from 1>}`, or `null` for a navigation, a form, a cron's run, an action a worker submitted and a live page rendered again |
| `route` | The request `route` is run on: `method`, `path` (with its query string) and, in a `handle_render`, `params`, the values the server gave each query. `null` when `route` already ran (the second trip), for a cron, or for an action a worker submitted. Not in a `submitted_prefetch` |
| `body`, `body_text`, `body_hex` | When the CALL carries the request (`route` is not `null`): the request's own body, what `route` reads as `req.body`. Exactly one of them: JSON (sent as `JSON.stringify` writes it, with no spaces), text, or bytes as hex |
| `data`, `data_text`, `data_hex` | When it does not (the second trip, a cron's run, an action a worker submitted): the action's data, what `prefetch` and `handle` read as `ctx.data`. Exactly one of them, as for `body`. The other name is not a field of such a CALL, and is refused |
| `rows` | In a `handle_render`: one row set per query of the action's prefetch, in order, each named by its `key` (the name your prefetch returns it under), with its `columns` and `rows` |
| `answer` | Optional: the answer the trip was given, which replay compares with. `handlers`: the fingerprint of the handlers that gave it, 32 hex digits, or `null` when not known. `hex`: the answer as the sidecar sent it, as hex. An export writes it from the record; it is not meant to be edited by hand |

A cell is an integer, a string (text), `null`, `{"real": 2.5}`,
`{"blob": "00ff"}` (bytes as hex), `{"text_hex": "fffe"}` (text that is
not UTF-8), or `{"real_bits": "7ff8000000000001"}` (a NaN, by its bits).
A real is always written as `{"real": ...}`, so that `1` and `1.0`
stay apart, as they do in SQLite. A column name or a path that is not
UTF-8 is `{"hex": "..."}`.

The text is checked as the server checks the requests it sends: an
action of this build, a kind its handlers are given, every field in
its place and none other, and every limit (the body limit, the path,
the parameters, the number of columns, a cell's size, the room a
request has for rows). A refusal names the field and the limit:

```
error: bad.json: operation: "create_products": no action of this build has that name
```

An answer is refused when it is not one of this trip: fewer bytes than
an answer's tag, number and flag, another tag, or the number of another
trip (`request_id` edited: give it back, or remove the answer).

The text writes the trip exactly: written as text and read back, it is
the same bytes the server sent, and the same answer. It cannot run one
phase alone (`render` on rows you write, without `handle`), generate
inputs for you, or keep a prompt open between runs.

### Keeping cases: a folder of texts

A text that carries its answer is a test: replayed, it says whether
your handlers still answer it as they did. Keep the ones that matter,
a bug you fixed or a page you care about, in a folder of their own, and
replay the folder:

```
tiger-web failures --export=cases/lamp.json tiger_web.db b629f562
tiger-web failures --export=cases/cart.json tiger_web.db 3f9a0c51
tiger-web replay cases
```

Replay reads every file named `*.json` in the folder, in the order of
their names (a folder inside it is not read), and checks each one
before any runs: a text it refuses refuses the run, naming it, so a
case is never passed over. Then each is given to your handlers in a
node process of its own, as `--all` does, with their output held back,
and a line is said for each:

```
same: cases/cart.json
different: cases/lamp.json
  the handlers are the ones that gave the text's answer: its CALL was edited since, or a handler depends on something it was not given
  status
    recorded      "ok"
    now           "version_conflict"
not compared: cases/tried.json: it carries no answer (replay it alone to run it)
replayed 2 texts of cases: 1 same, 1 different (1 with the text's handlers, 0 with handlers changed since); 1 not compared, carrying no answer
Each text ran in a process of its own. Replay one alone to see its handlers' output
and what its answer is now: tiger-web replay cases/<file>.json
```

A text with no answer is not run, and changes no verdict. The exit code
is 0 when every text gave its answer, 1 when one did not (or gave none
in 10 seconds), and 2 when a text was refused, the folder holds none,
or none carries an answer to compare with. A script or a test run can
rely on it, as for `--all`.

A case's answer is the one its request was given when it was recorded.
After you change what a handler should answer, the case says
`different`: make the request again (`tiger-web dev` records it),
delete the old case and export the new record in its place, or delete
the case. Replay writes nothing, not even an answer, and an export
never writes over a file.

### Checking that your handlers are deterministic: `--all`

Your handlers must give the same answer whenever they are given the
same request: a live page is rendered again with them, and replay
relies on it. The build and the sidecar refuse the clock, randomness
and the outside in a handler. They cannot see a variable kept at the
top of a module, a file a handler reads or the environment. Replaying
every request your tests made finds those:

```
tiger-web replay --all test.db
```

It replays every record in the file, oldest first, each request in a
fresh node process of its own, so a handler that reads what an earlier
request left behind answers differently than it did. It prints nothing
for a request that answers as recorded. It names each one that does
not, with what differs, and then counts:

```
different: 9c1d0e4f2a7b48c6b3e5d1f0a2c4e6b8 CALL 1 .count_seen(5), recorded 2026-12-12T09:14:03.512Z
  the handlers are the ones recorded: a handler depends on something it was not given
  page differs from line 1, column 9
    recorded      <p>seen=2</p>
    now           <p>seen=1</p>
replayed 13: 12 same, 1 different (1 with the handlers recorded, 0 with handlers changed since); skipped 1
  skipped 1: a worker's run (never replayed)
1 differ with the handlers that were recorded: a handler depends on something it
was not given: state kept at the top of a module, the environment, a file it reads.
Each CALL ran in a process of its own. Replay one alone to see its handlers' output:
tiger-web replay test.db <reference>
```

Each difference says whether your handlers changed since it was
recorded, and the count splits the differences the same way. In a
test run, differences with the handlers recorded are the ones to look
at; after an edit, a record of before may differ because of it.

What your handlers print is not shown: replay the one named, alone,
to see it (`tiger-web replay test.db 9c1d0e4f`). A record that cannot
be replayed (the table below) is skipped and counted, not an error.

Each request has 10 seconds: the 5 a handler is given live, and 5 to
start its node process. A handler that runs forever only when replayed
(it waits for something an earlier request set) is stopped there, with
anything it started, and named as a difference:

```
different: 4b7e1c0d9a2f43e8b6d5c1a0f9e8d7c6 CALL 2 .wait_primed(12), recorded 2026-12-12T09:14:05.031Z
  the handlers are the ones recorded: a handler depends on something it was not given
  no answer in 10 s: its process was killed (live, a CALL is given 5 s)
```

Replaying one request alone has no time limit, so that you can stop in
it with a debugger.

The exit code is 0 when every request replayed gave its recorded
answer, 1 when one did not, and 2 when nothing could be replayed or
your handlers' process could not start. To make it part of your tests:

1. Build the server, and start it on a new database of its own for the
   test run, keeping every request (`--failures-calls`) in a ring large
   enough for the whole run (`--failures`, at most 16,384):

   ```
   tiger-web build src/
   tiger-web start --port=3000 --db=test.db --failures-calls --failures=4096 -- sh -c 'exec node --import tsx node_modules/tigerweb-node/src/bin/tigerweb-sidecar.ts "$SHM" "$SOCK"'
   ```

2. Run your tests against it.
3. Replay them all, from the project's directory, while the server
   runs or after it stops:

   ```
   tiger-web replay --all test.db
   ```

4. Fail the test run when it exits with anything but 0.

`tiger-web dev` keeps every request too, so `tiger-web replay --all
tiger_web.db` checks a session of clicking. Its file holds earlier
sessions' requests as well: a handler you edited since gives
`different` for them, which is no fault. Start the check from a new
database to see only what the handlers do now.

What `--all` cannot tell you: it checks only the requests that were
made, so a path your tests never take is not checked; a handler's
first request after a start saw nothing left behind, so it passes
whatever the handler keeps; and a file or variable a handler reads
gives the same answer if it has not changed since.

Each request starts a node process, a third of a second: four are
started at once, so a few hundred requests take under a minute and a
full ring of 4,096 about nine.

### What replay refuses

| Message | Why |
|---|---|
| `no record has this reference` | The reference is not in the file, or has been written over |
| `its inputs were not kept` | A production record without `--failures-inputs`: the request is not in it |
| `no CALL was sent for it` | It failed before your handlers were asked anything |
| `a worker's run is never replayed` | A worker reaches outside the server. Its record says why its run failed; the action it named, or its failure action, is replayed |
| `recorded in another protocol version` | Recorded by another version of the framework |
| `recorded with another registry of actions` | The project has gained or lost an action since: its numbers name other actions now |
| `its handler is native Zig` | A Zig handler is called with no request to record |
| `its frames do not match their checksum` | The record is damaged, or a running server wrote over it while it was read |

### What replay is, and is not

Replay runs your handlers as they are now on the input they were given
then. When nothing in your handlers changed, a `same` verdict says
they depend only on what they were given, and `different` that they
read something else: state kept at the top of a module, the
environment, a file. When you changed them, the verdict says whether
the change changed this answer: a regression check, not a
reproduction.

It does not replay a worker's run, a sequence of requests, or the
request's HTTP bytes (the record holds what your handlers were given,
not the request as the browser sent it). It replays one trip whole: it
does not run one phase alone. To run a trip with an input you edit,
write it as text (above).
