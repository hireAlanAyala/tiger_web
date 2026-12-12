# When something fails

When a request fails, your user sees the framework's failure page. It
says only what is known: that nothing was changed, that it failed, or
that it was saved and cannot be shown. It never shows why. The why is
kept for you, under a reference the page shows.

## The reference

Every failure page ends with a line like this:

```
Reference: 3f9a0c51d27e4b8890a1c6d2e5f70b13
```

It is 32 hex digits, random, and different for every request. It tells
nothing about your application to whoever reads it, so a user can send
it to you, and you look it up.

## The server's log

Every line the server writes about a failed operation begins with its
reference. Each failure has one summary line:

```
ref=3f9a0c51d27e4b8890a1c6d2e5f70b13: given up: request .create_order at handle_pending: sidecar_failed (application), nothing_applied
```

It names the operation, the step it was in, the cause and what the user
was told. When your handler threw, a line before it holds what it threw.
A worker that did not return has a line of its own, with its dispatch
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

## The failure record: `tiger-web failures`

The server also keeps each failure in a file beside the database,
`app.db.failures`. List what it holds, newest first:

```
tiger-web failures app.db
```

Each line is the time (UTC), the reference, the cause's kind and cause,
the operation, what kind of work it was (a request, a worker's run or
completion, a cron, a live page's update) and what the user was told.

Show a reference's records in full, by the reference or its first 8 or
more digits:

```
tiger-web failures app.db 3f9a0c51
```

You get every field the server knows, what your handler threw, and,
when the record kept them, the request your handler was given (its
operation, id, time, visitor, user, body, and the rows of each query)
and the size of what came back. The kept request holds the operation's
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
page that could not be sent or updated, a worker that did not return
(once per run, however often its outcome is delivered), its completion
when that failed, and a cron's run that failed. A worker or cron put
off because the server had no room is not a failure, and is not
recorded.

## The flags

| Flag | What it does |
|---|---|
| `--failures=<N>` | Keep the newest N records, 256 by default, at most 16,384. `--failures=0` keeps no file |
| `--failures-inputs` | Keep, with each failure, the request your handler was given and what it answered. Off by default in production: it puts your users' data (bodies, rows) in the file |
| `--failures-calls` | Keep every request your handlers were given and what they answered, not only failures, in the same file. Implies `--failures-inputs`. For development: `dev` passes it |

The file is sparse: a failure without inputs takes 4 KiB of disk, one
with inputs at most 516 KiB, and a server that never fails takes almost
nothing. When the file is full, the oldest failure is written over.

A file that is not of this server's shape (another version, or another
`--failures`) is moved aside to `app.db.failures.aside-...`, never
deleted. `tiger-web failures app.db.failures.aside-...` reads it.

## What `tiger-web dev` keeps

`dev` passes `--failures-calls` and `--failures=4096`: on your machine,
every request your handlers were given and what they answered is kept,
whether it failed or not. A record that did not fail says `answered`
where a failure says what the user was told, and has no cause. Its
file is beside the development database, `tiger_web.db.failures`.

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

## What it does not do yet

Replaying a record, running your handlers again on the recorded
request and comparing what they answer, is not built. The record keeps
what replay will need, for both trips of a request.
