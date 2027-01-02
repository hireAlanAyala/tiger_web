# When something fails

When a request fails, your user sees the framework's failure page. It
says only what is known: that nothing was changed, that it failed, or
that it was saved and cannot be shown. It never shows why. The why is
kept for you, under a reference the page shows. What your page's own
code is told is in [when a call fails](after-a-write.md#when-a-call-fails).

Under `kissly dev` the page shows you the why as well: what your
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

Under `kissly dev`, the failure page shows the failure's record
under its message. A handler that throws gives a page like this:

```
This could not be done

Nothing was changed. Trying again will not help.

Reference: 3f9a0c51d27e4b8890a1c6d2e5f70b13

For the developer. This server was started with --development
(kissly dev starts it so): its failure pages show their record.
Without it, a page ends above.

error[sidecar_failed]: .create_order: it stopped with an error
  --> src/pay.ts:31:11
  = saved: nothing
  = cause: [handle] .create_order: card number missing
  = help: correct your code there

stage      handle_pending
call took  under 10 ms

Read it in full, then run it again, in the project:

kissly failures 3f9a0c51d27e4b8890a1c6d2e5f70b13
kissly replay 3f9a0c51d27e4b8890a1c6d2e5f70b13
```

Copy a command and run it in your project: the first
shows everything the record holds, the second runs your handlers again
on the request (below, "Replay"). When the page's script made the
request, the page shows the same in its failure notice.

What the page says beside the record:

- A request that failed before it held a place in the server (no
  sidecar was ready, or every place was busy) has no record and no
  reference. The page says so, and where to look: the terminal that
  runs the server.
- What happened, and what to do about it, are the same words the
  server's log, `kissly failures` and `kissly check` say
  ([every cause](#every-cause)).
- A record that could not be kept says why: more than 8 failures in
  one tick, a write that failed, or no room on the disk when the server
  started.
- A record replay cannot run says why: no request was sent to your
  handlers, or its inputs were not kept.

Your handler's error text is shown as text, whatever it holds: HTML in
it is not markup, and a line break in it cannot end the event a page's script is answered
with.

Only a server started with `--development` does this, and `dev` starts
it so. A server you deploy with `kissly start` says only
what is known and the reference: what your handler threw can hold
anything your code put in it, and your users read that page.

## The server's log

Every line the server writes about a failed action begins with its
reference. Each failure has one summary line:

```
ref=3f9a0c51d27e4b8890a1c6d2e5f70b13: error[sidecar_failed]: request .create_order (application, handle_pending): it stopped with an error, at src/pay.ts:31:11; saved: nothing; cause: [handle] .create_order: card number missing; help: correct your code there
```

It holds what every error of Kissly does, in the order they all have
it, on one line: the cause's name, the action and the step it was in,
what happened, your file and line, what of it is saved, what your code
or the database said, and what to do.
A worker's run that failed has a line of its own, with its dispatch
and why:

```
ref=8c04...: error[worker_failed]: worker .charge_order (dispatch op=412 index=0): it stopped with an error, at src/charge_order.ts:18:9; saved: nothing; cause: [worker] .charge_order: card declined; help: correct your code there. The run is not made again. Its failure action .charge_failed is submitted
```

The first word in brackets says whose problem it is:

| Word | Meaning |
|---|---|
| `application` | Your code: a handler threw, or a query or write it gave failed |
| `limit` | A framework limit your code reached: a page or result too large, a worker past its timeout |
| `infrastructure` | The server or the machine: no sidecar, no answer in time, no room, a process that ended |
| `protocol` | An answer no correct sidecar gives: a bug in the SDK, not in your code |

When your handlers' SDK answered with a failure, the cause says what
kind it was. The SDK tells the server, with every failure, which of
four it is; `kissly failures` shows it as `class`:

| Cause | Class | What happened |
|---|---|---|
| `sidecar_failed` (a worker's run: `worker_failed`) | `threw` | Your code threw, whatever it threw |
| `sidecar_assertion` | `assertion` | An `assert` in your code was not given `true`, caught or not. Its text says where |
| `sidecar_limit` | `limit` | Your code passed a limit at the call that passed it: a 22nd write, a page too large, data past what a worker may name. Its text names the limit (`reference-limits.md`). Or a query read, or SQL was given, a whole number past what JavaScript holds exactly ([Values](actions.md#values)) |
| `sidecar_call_unreadable` | `call_unreadable` | The SDK could not read what the server sent it, and ran none of your code: a bug in the SDK or the server |

None of them costs your handlers' process: it takes the next request
as if this one had not failed. A record written before protocol 26 has
no class: `failures` says so, and its `sidecar_failed` was any of them.

Under `kissly dev` an assertion stops the server, so that it is not
missed: its record is written, the failure page is sent, then the
server exits, and `dev` prints the record's text (where the assertion
is) and starts the server again when you next save a file. A worker's
assertion stops it too. A server you deploy never stops for one: the
request fails, as for a throw.

A write that did not run is told by what the database said of it, and
each is another thing to do. Nothing of the action is saved, whichever
it is:

| Cause | What the database said | What to do |
|---|---|---|
| `write_constraint` | a rule of the table refused the row (`CHECK`, `UNIQUE`, `NOT NULL`, a foreign key) | refuse it in the handle first ([rules](rules.md)), or change the rule in a migration |
| `write_refused` | it cannot run this SQL: a table or column it does not have, a mistake in it | compare the names with your migrations |
| `write_rows_unexpected` | it changed another number of rows than its `rows` said | read the rows first, and refuse |
| `database_locked` | another program held the database for longer than the server waits (1 second) | end what that program does there. The browser is told that trying again can work |
| `disk_full` | there is no room left on the disk, or under 64 MB of it | free some. The browser is told that trying again can work, and it does once 128 MB are free |
| `database_not_writable` | the server may not write the file | its files are another user's, or its disk is read-only |
| `database_damaged` | a part of the file was changed by something else | restore your last backup |
| `not_a_database` | the file is not a database any more | restore your last backup |
| `database_fault` | the disk failed | look at the disk (`dmesg`): your code is not at fault |
| `clock_behind` | nothing: the last save is more than an hour ahead of the clock, and none is tried | [When the clock is wrong](build-dev-deploy.md#when-the-clock-is-wrong) |

While the server takes no save, for a full disk, a lock or the clock, the
first refused has its line and its record. The others are counted, in one
line a minute, so that they do not push your real failures out of the
record ([When it stops saving](build-dev-deploy.md#when-it-stops-saving)).

A query of a prefetch gets those of the database's file as well: `database_locked` and
the four after it. The record says what
the database said, which write it was and its SQL. For the first three,
which your code can put right, it ends with the file and line of the
`db.execute`:

```
CHECK constraint failed: product_inventory_not_negative, in write 1: UPDATE products SET inventory = inventory - ?2 WHERE id = ?1 (at src/oversell.ts:22:3)
```

The same SQL written twice in one `handle` is two lines, and both are
said: `src/book.ts:28:5 or src/book.ts:31:5`. Which of them ran is not
known.

A `route` that ran and did not accept the request has a cause too. The
browser gets the answer of an address that does not exist, and under
`dev` the page says which of the three it was:

| Cause | What your `route` did | What to do |
|---|---|---|
| `route_null` | returned `null` | nothing, if you meant to refuse it: no other route is tried. Otherwise the page sent another shape than the route reads |
| `route_nothing` | ended without a `return` | return an object to run the action, or `null` to turn the request away |
| `route_id_malformed` | returned an id that is none: not 32 lowercase hex digits, or 32 zeros; the log and the record show it | look at where the page gets the id |

`dev` records all three. On a server you deploy only `route_nothing` is
recorded: any visitor can cause the other two as often as they like, and
would push your real failures out of the record. The log says them, and
is not filled either: in a minute, the first of each action and cause has
its own line, and the rest are counted in one:

```
ref=5be1...: .create_order: turned away: its route returned null: the page sent the wrong shape, or a rule about typed input belongs in the handle
.create_order: turned away 41 more in a minute: its route returned null: the page sent the wrong shape, or a rule about typed input belongs in the handle
```

Requests to addresses that are no route's are said the same way: the
first in a minute with its address, then how many more there were.

An address that is an action's but for its `:id` runs nothing either: an
id is 32 lowercase hex digits, not all zero. The log names the action and
what stood in the id's place, and under `dev` the page does too:

```
unmapped request: get /book/abc fd=9: .show_book: the id in the address is none (one is 32 lowercase hex digits, not all zero; a parameter of another name, as `:slug`, takes any text), so the action did not run: abc
```

Look at the link that led there. If the address is meant to hold a name
and not an id, call the parameter something else in the route.

A `db.query` that finds a second row is `query_several_rows`, the
application's too: its record names the query and its SQL
([the rows](actions.md#prefetch-the-rows)). SQL that asks for the current time is
`query_failed` or `write_refused`, and its record says to pass `ctx.now`.

So are the answers a handle may not give. The build refuses each where
it can read it in your code, and the server refuses it when it comes all
the same, nothing of it saved:

| What the handle did | The build says | At run time |
|---|---|---|
| Ended without a status, or returned an empty one | `handle_return_missing` | `sidecar_failed`: "handle returned nothing" |
| Returned a status the build did not read in it | `status_not_literal` | `status_unknown`; the render is not run |
| Wrote, dispatched a worker or changed the session for a GET | `get_writes` | `get_writes`; use POST |

Nothing of the request was saved. Which rules belong in your schema,
and which in your handlers: [rules](rules.md).

### Every cause

What each says, wherever a failure is told, and what to do. The
sentence is about the action, the worker or the cron it names.

| Cause | What happened | What to do |
|---|---|---|
| `sidecar_failed` | it stopped with an error | correct your code there |
| `answer_over_limit` | its answer is over a limit | show less at once: a part of the rows, with a link to the next |
| `answer_violation` | the server cannot read what its handlers answered | build the project again, and start it. If it comes again, it is a fault of Kissly, not of your project: report it, with these lines |
| `query_failed` | a query of its prefetch failed | compare the names in it with your migrations |
| `write_failed` | the database refused a write | compare the write with the rules of its table, in your migrations |
| `handle_refused` | it wrote or dispatched more than a handle may | save less in one action, or give the rest to a worker |
| `page_too_large` | its page is larger than an answer holds | show less at once: a part of the rows, with a link to the next |
| `commit_failed` | the server could not write its own part of the save | start the server again. If it comes again, report it, with these lines |
| `no_room` | there was no room for what it asked for | wait until the work before it is done: a worker that takes long holds its place |
| `no_log` | it dispatches a worker, and the server keeps no log now | look in the server's log for why it stopped, then start the server again |
| `send_failed` | it could not be given to its handlers | wait until they run again: the server's log says what stopped them |
| `sidecar_closed` | the process that runs its handlers ended before it answered | the server's log has what the process said last: a callback that threw, an exit, a panic, or no memory left |
| `time_limit` | it gave no answer in 5 s | look for a loop that does not end, or work for a worker. One process runs one action at a time, so it may have been another's |
| `worker_failed` | it stopped with an error | correct your code there. The run is not made again |
| `worker_result_too_large` | its result was larger than a worker's may be | name less in it, and save the rest |
| `worker_queries_too_many` | it asked more queries than a worker may | ask for several rows in one query |
| `worker_deadline` | it was not done in the time it has | give what it calls a time limit of its own, or the worker longer, with `// timeout` |
| `worker_process_ended` | the process that runs it ended before it was done | the server's log has what the process said last: a callback that threw, an exit, a panic, or no memory left |
| `worker_server_restarted` | the server was started again before it was done | look at what it does outside, as a payment, before it is asked for again: it may have been done |
| `refusal_unkept` | it wrote, and then refused without `keep` | refuse before the first write, or say `keep` to save what it wrote |
| `items_undeliverable` | its answer is for the page's script, and no script asked | answer with the whole page, `page.html` with no place named, when `ctx.call` holds nothing: no call of the page's script asked |
| `request_deadline` | it waited too long for its turn, and was not run | look for the actions that take long: `kissly trace` shows them |
| `items_unplaceable` | its answer puts an element into a page, or takes one out, and the whole page was asked for | answer with the whole page, `page.html` with no place named, when `ctx.call` holds nothing: no call of the page's script asked |
| `query_several_rows` | a `db.query` of its prefetch found more than one row | read a list with the query for all rows, or have the WHERE name one row |
| `status_unknown` | its status is not one the build read in it | name each status where it is returned, as it is written in `render`: the build reads it there |
| `get_writes` | a GET wrote | read in it, and write in an action that a POST asks for |
| `sidecar_assertion` | an `assert` in it did not hold | look at what it is given there: either the rows or the assertion are wrong |
| `sidecar_limit` | it went over a limit | framework/guide/reference-limits.md has each limit, and what to do instead |
| `sidecar_call_unreadable` | its handlers could not read what the server gave them, and did not run | build the project again, and start it. If it comes again, it is a fault of Kissly, not of your project: report it, with these lines |
| `write_constraint` | a rule of the table refused a write | look for the row before the write, and refuse with a status of your own; or change the rule, in a migration |
| `write_refused` | the database cannot run a write of it | compare the names in it with your migrations |
| `write_rows_unexpected` | a write changed another number of rows than it said | read the rows first, and refuse when they are not as the write needs them |
| `database_locked` | another program held the database's lock | end what it does there, and try again |
| `disk_full` | there is no room for the database | make room on its disk (`df -h` shows what is free), and try again |
| `database_fault` | the database's disk failed | look at the disk (`dmesg`): your code is not at fault |
| `route_null` | its route returned null | return the action's id and data in every path that is meant for it; one that is refused on purpose is no mistake |
| `route_nothing` | its route returned nothing | a path through it has no `return`: add one, of the id and data or of null |
| `route_id_malformed` | its route returned an id that is none | an id is 32 hex digits in small letters: give the one in the address, or none for a new one |
| `database_not_writable` | the server may not write the database | `ls -la` in its folder says whose the files are: run the server as that user. Or its disk is mounted to be read only |
| `database_damaged` | the database's file is damaged | put your last backup in its place, with `kissly restore` |
| `not_a_database` | the database's file is not a database any more | put your last backup in its place, with `kissly restore` |
| `clock_behind` | the last save is more than an hour ahead of the clock | set the clock right, or start the server with --clock-is-right=<today> when it is |
| `pack_expired` | it saved a file that was added over an hour before and never saved | have the file added again, and saved within the hour |
| `pack_not_read` | it saved the name of a file that was saved before and that none of its rows holds | read the row that holds the file in the prefetch: that shows who may use it |
| `pack_deleted` | it saved the name of a file that was deleted | have the file added again: a deleted file is not kept a second time |
| `pack_not_deleted` | it tried to delete a file that it may not delete | give the deletion the name as a row of the prefetch holds it, and delete or change that row in the same handle |
| `pack_not_shown` | its render answered with a file that cannot be shown | give `page.pack` the name a row holds, and link to it: the page's script can be given no file |

### A request that is too large

A request whose body is over your project's `body_max`, or whose address
and headers together are over 8,192 bytes, runs none of your code. The
page says that nothing was changed, that what was sent is too large, and
the limit; a call from a page's script gets the same words in a notice.
It has no reference and no record, because no action was named yet. The
log has one line for it, which names the limit and what sets it:

```
request too large: a body of 15000 bytes, the limit is 8192: body_max in .framework sets it
```

`body_max` is yours to raise (`build-dev-deploy.md`). The 8,192 bytes of
address and headers are fixed: send long text in a body (a form with
`method=post`), not in the address, and keep little in cookies.

The page arrives even while the browser is still sending, up to 64 MiB
or 30 seconds of it. Past that the connection is cut, and the browser
shows an error of its own.

### When the server itself stops

A bug in the server, or a Zig handler that panics, ends the server: it
goes no further with a state it cannot trust. What a transaction had
committed is saved; the one it was in is not. Its last words are on its
standard error, not in the failure record:

```
thread 7139 panic: reached unreachable code
stack: 0x12cac64 0x13081cc 0x1258880 ...
src/app.zig:528:54: 0x13081cb in commit_dispatch (server)
...
```

Keep them: they are what a report needs. It ends within 5 seconds, by
SIGABRT, even when nobody reads what it writes; on a slow machine the end
of the lines may be cut, and the addresses after `stack:` never are. Until
then it holds its port and its database, so run it under something that
starts it again when it has ended ([systemd](on-the-internet.md#4-run-it-with-systemd)'s
`Restart=always`, a container's restart policy).

## The failure record: `kissly failures`

The server also keeps each failure in a file beside the database,
`site.db.failures`. This lists what the record holds, newest first:

```
kissly failures
```

It reads the project's own data, the folder `data` names in `.framework`
(the project's folder when there is no such line): what `dev` runs on.
On the machine of a site, name the site's folder, as in `start`:

```
kissly failures --data=/var/lib/shop
```

Each line is the time (UTC), the reference, the cause's kind and cause,
the action, what kind of work it was (a request, a worker's run, an
action a worker submitted, a cron, a live page's update), what the user was told, and
how long its call to your handlers took:

```
time (UTC)                reference                         kind  cause  action  work  what was told  call took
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
kissly failures 3f9a0c51
```

First comes what your handler threw, at its line in `src/`. Then every
field the server knows (`call took` among them) and, when the record
kept them, the request your handler was given (its action, id, time,
visitor, user, the request's body or the action's data, and for each
query its name and its first rows: `item: no row` is often the answer)
and the size of what came back. The kept request holds the action's
random seed too, so it gives back every value `ctx.random` drew: keep
these files as you would those values.

A request that took two trips to your sidecar (its `route` and
`prefetch` first, then `handle` and `render`) has a request per trip,
numbered 1 and 2: `--call=2` shows the second trip's alone.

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

## What is kept, and how much

`start --failures=<what>` says what is kept. Each keeps what the one
before it keeps too:

| | |
|---|---|
| `--failures=failures` | That a request failed, and why. What a server does without the flag |
| `--failures=inputs` | Also the request your handler was given and what it answered, for each failure. It puts your users' data (bodies, rows) in the file |
| `--failures=calls` | Also every request that did not fail, and what your handlers answered. For development: `dev` passes it |

How many are kept is a line of `.framework`, read each time the server
starts:

```
failures_max = 1000
```

The newest are kept: 256 without the line, at most 16,384, and 0 keeps
none. `kissly dev` keeps 4,096 without the line, as every request is
a record there.

The server reserves the file's whole size on the disk when it starts
(130 MB for 256 records), so a disk too full for it shows then, not
when a failure needs recording. The record is kept only when 64 MB stay
free after it: with less, the server says so and the site runs without
one. With `--failures=calls` (`dev`) the file is not reserved:
it takes disk only as records are written, a failure without inputs 4
KiB, one with inputs at most 516 KiB. When the file is full, the
oldest record is written over.

A file that is not of this server's shape (another version, or another
`failures_max`) is moved aside to `site.db.failures.aside-...`, never
deleted. `kissly failures <that file>` reads it.

## A wrong answer that did not fail

A live server makes no record of a request that did not fail. If a customer
is given $40 back where it should have been $60, and nothing stopped, the
database holds the 40, and nothing says what your action was given when it
chose it. Two things help, and both are written before it happens:

- **An `assert` on what must be true.** `assert(refund === paid - kept)` turns a
  wrong answer into a failure: nothing is saved, and there is a record. Add
  `--failures=inputs` to keep what the action was given.
- **A row that says why**, saved with the change: the amounts it was worked out
  from, beside the refund.

`--failures=calls` does keep every request, and works on a live server. Know what
it does there: it holds your users' data, it writes over old failures sooner, and
it keeps a number of requests and not a number of days.

## What `kissly dev` keeps

`dev` passes `--failures=calls` and `--development`: on your machine,
every request your handlers were given and what they answered is kept, whether it failed or not, and a
failure's page shows its record. A record that did not fail says `answered`
where a failure says what the user was told, and has no cause. Its
file is beside the development database, `site.db.failures`.

These are what `kissly replay`, below, runs again.

The listing shows failures only, as in production. Add `--calls` to
list the rest too, each marked `call 1` or `call 2` (which trip):

```
kissly failures --calls
```

Successes share the file with failures, so a busy session writes over
an old failure sooner: 4,096 records are minutes to hours of clicking,
seconds of a load test. The file stays small on disk all the same:
each record takes 4 KiB and the size of its request and answer.

`kissly failures` is a command of your project's server. It needs
no `kissly build`: in a project only run with `dev`, it reads with
the server `dev` built, so this works as it is:

```
kissly failures
```

## Replay: run your handlers again on a recorded request

`kissly replay` gives a recorded request to your handlers as they
are now, shows what they print, and says whether they answer what they
answered then:

```
kissly replay 3f9a0c51
```

It runs your handlers in a node process of their own, through the same
code the sidecar answers with, with the same guard against the clock,
randomness and the outside. It opens no database: what your queries
returned is in the record. It applies nothing, runs no worker and sends
nothing. You can run it while `dev` runs.

It builds first, so an edit you have not built is what runs, and what
the build refuses is shown and nothing is replayed (exit 2). That is
half a second; after a change of your routes, queries or actions the
server is compiled too, which takes seconds and is said. The server you
ship (`framework/bin/server`) is not touched: `kissly build` makes
that one.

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
`tsconfig` alias. `kissly failures --data=/var/lib/shop <reference>` shows it as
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
   commands below, with the reference filled in. A page from a server you deployed shows a
   reference: `kissly failures --data=/var/lib/shop` lists the failures,
   newest first.
2. Read it: `kissly failures 3f9a0c51` shows what your
   handler was given and what it threw.
3. Replay it: `kissly replay 3f9a0c51`. It fails again,
   with its stack.
4. Add a `console.log` or an assertion to the handler, and replay again.
   No request, no browser, no restart: the same input every time.
5. Attach a debugger. Replay runs your handlers with `node`, which reads
   `NODE_OPTIONS`:

   ```
   NODE_OPTIONS=--inspect-brk kissly replay 3f9a0c51
   ```

   Node waits for a debugger before it runs anything: open
   `chrome://inspect`, or attach your editor's, and set a breakpoint in
   the handler. Replay waits as long as the debugger holds it; without
   a debugger, a handler that does not answer in 10 seconds is stopped.
6. Fix the handler and replay: the verdict is now `different`, which is
   what you want. The new page or status is shown beside the old.

### Keeping a record: `--export`

The ring is written over as new requests come. To keep a record, for
a bug report or a test, copy it to a file of its own:

```
kissly failures --export=bug.failures 3f9a0c51
kissly replay bug.failures
```

The file is the failure record's own format, holding only that
reference's records (`--call=<n>` takes one trip), each with its
checksum, so it is read and replayed as the database's file is, and a
damaged copy is refused. A file of one reference needs no reference
on the command line. It holds the request's data, its users' data in
production: keep it as you would that.

### Editing a request and running it: a CALL as text

A record holds what your handlers were given, exactly. To try a
different input (another body, a row your query did not return, a time
or a user), or to keep a request as a test, write it as text:

```
kissly failures --export-text=lamp.json b629f562
kissly replay lamp.json
```

That writes one trip (`--call=<n>` picks it when the request took two):
what your handlers were given, and, under `answer`, what they answered.
Replay tells a text from a record by what is in the file, whatever its
name. It reads the text as it reads anything from outside, encodes it
with the code the server sends its requests with, and gives it to your
handlers through the same code as a live request.

- **With its `answer`, the text is a test.** What your handlers answer
  now is compared with it, as a record's answer is: `same`, exit 0, or
  `different`, exit 1, with what differs, and whether your handlers
  changed since it was recorded.
- **With `answer` deleted, it is an experiment.** Nothing is compared.
  Replay shows the request, what your handlers print, and their answer
  decoded: the status, each write with its SQL and parameters, each
  worker dispatched, the session change, and the page in full. A handler
  that throws shows what it threw and its stack. Exit 0 when your
  handlers answered, 1 when they refused the request (a handler threw,
  or the SDK's limits refused its answer).

Either way the exit is 2 when the file was refused or your handlers
could not start.

The text holds the request's data as it was sent, your users' data in
production, and nothing is taken out of it. Change what is private
before you commit it. Change it in the `answer` too, or run the request
again with the new data in `dev`, and write the text from that: the
answer is bytes, and is not edited by hand.

### Keeping requests as tests: a folder of texts

Put the texts in a folder, and give replay the folder:

```
kissly replay kept/
```

It runs every text in it, in the order of their names, each in a fresh
node process, and says a line for each:

```
same: 01-create-lamp.json
different: 02-lamp-exists.json
  the handlers have changed since this was recorded
  status: recorded "version_conflict", now "ok"
ran 2: 1 same, 1 different, 0 with no answer to compare; refused 0; left out 0
```

The exit is 1 when any differs, and 2 when none does but one could not
be read, or there was none. A file that is not a text is left out, and
named. When a difference is what you meant, write the text again from a
new request.

A request from a live site holds a real person, and a file you commit
stays in git for ever, also after you delete it. For a test, make the
request yourself under `dev`.

This tests your handlers alone: the rows are the ones in the text, and
no SQL runs. `kissly check` tests an action with its database.

#### A worked example: the example shop

A product sent with its closing brace missing is turned away: its
route catches the body that is not JSON and returns `null`. Under
`kissly dev` that is kept too, and `kissly failures` lists it:

```
2026-12-13T00:03:00.077Z  b629f5621b44fb61232b155b37d1a7ca  application  route_null  .create_product(1)  request  nothing_applied  under 10 ms
```

Write it as text:

```
kissly failures --export-text=lamp.json b629f562
```

```json
{
  "framework_call": 5,
  "kind": "handle_render",
  "request_id": 2,
  "operation": "create_product",
  "id": null,
  "context": {
    "time_us": 1797120180077123,
    "time": "2026-12-13T00:03:00.077Z",
    "visitor": "4276b598cce9120cbf29db6a37366e35",
    "user": null,
    "seed": "572ea4226c88c5a05d27e57f8f791ddda69469beb30e849a77246a2960346ec7",
    "call": null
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
    "protocol": 28,
    "handlers": "5f0b1c7e93d24a68b1f7c0e2a9d43b16",
    "bytes": "110000000000000004020100010000"
  }
}
```

Run it, and the route turns it away again:

```
--- the handlers' output ---
--- end of the handlers' output ---
same: the answer is the recorded one, byte for byte (15 bytes).
```

The body was not JSON, so the text holds it as `body_text`. Delete
`answer`, since another is what you want to see, and replace the body
with the one you meant, as JSON:

```json
  "body": {"id":"0123456789abcdef0123456789abcdef","name":"Lamp","price_cents":1999,"inventory":5},
```

and run it again:

```
kissly replay lamp.json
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
```

Nothing was written: replay runs no SQL. To see what the handler does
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
NODE_OPTIONS=--inspect-brk kissly replay lamp.json
```

#### The shape of the text

| Field | What it is |
|---|---|
| `framework_call` | The text's version: `5` |
| `kind` | `route_prefetch` (the first trip of a request of two: `route` and `prefetch`), `handle_render` (`handle` and `render`, and `route` first when it carries the request), or `submitted_prefetch` (the first trip of an action a worker submitted: its `prefetch`) |
| `request_id` | The trip's number on the wire. Optional: 1 when left out |
| `operation` | The action's name. Not in a `route_prefetch`: its `route` decides |
| `id` | The action's id, 32 hex digits |
| `context.time_us`, `context.time` | The action's time: `now_us`, in microseconds, and as `2026-12-13T00:03:00.077Z` (UTC, to the millisecond). Give either, or both alike |
| `context.visitor`, `context.user` | Who is asking, 32 hex digits, or `null`. A request has a visitor; a cron's run and an action a worker submitted have neither. One action can be both a request and a submitted one: the visitor tells which |
| `context.seed` | The seed of the handlers' `random`, 64 hex digits |
| `context.call` | Which call of which page it was (`ctx.call`): `{"page": <32 hex digits>, "order": <from 1>}`, or `null` for a navigation, a form, a cron's run, an action a worker submitted and a live page rendered again |
| `route` | The request `route` is run on: `method`, `path` (with its query string) and, in a `handle_render`, `params`, the values the server gave each query. `null` when `route` already ran (the second trip), for a cron, or for an action a worker submitted. Not in a `submitted_prefetch` |
| `body`, `body_text`, `body_hex` | When the CALL carries the request (`route` is not `null`): the request's own body, what `route` reads as `req.body`. Exactly one of them: JSON (sent as `JSON.stringify` writes it, with no spaces), text, or bytes as hex |
| `data`, `data_text`, `data_hex` | When it does not (the second trip, a cron's run, an action a worker submitted): the action's data, what `prefetch` and `handle` read as `ctx.data`. Exactly one of them, as for `body`. The other name is not a field of such a CALL, and is refused |
| `packs` | In a `handle_render`, when its data has files: the names the server vouched for, which `ctx.packs` is made from. Left out when there are none. A name added by hand is taken as written: `replay` has no key to check it with |
| `rows` | In a `handle_render`: one row set per query of the action's prefetch, in order, each named by its `key` (the name your prefetch returns it under), with its `columns` and `rows` |
| `answer` | What was answered when the call was recorded: `{"protocol": <n>, "handlers": <32 hex digits or null>, "bytes": <hex>}`. The bytes are the whole answer, `handlers` the fingerprint of the code that gave it. Optional: deleted, or not there when none was recorded, nothing is compared. One that another version of `kissly` wrote with another `protocol` is refused: write the text again, or delete its `answer` |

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
error[text_refused]: bad.json is not a CALL the handlers can be given
  = cause: operation: "create_products": no action of this build has that name
  = help: correct that field. `kissly failures <reference> --export-text=<file>` writes a whole one
```

The text writes the trip exactly: written as text and read back, it is
the same bytes the server sent. It cannot run one phase alone (`render`
on rows you write, without `handle`), generate inputs for you, or keep
a prompt open between runs.

### Checking that your handlers are deterministic: `--all`

Your handlers must give the same answer whenever they are given the
same request: a live page is rendered again with them, and replay
relies on it. The build and the sidecar refuse the clock, randomness
and the outside in a handler. They cannot see a variable kept at the
top of a module, a file a handler reads or the environment. Replaying
every request your tests made finds those:

```
kissly replay --all --data=../shop-test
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
calls the server had no room to keep are not in this file: its log counts them
1 differ with the handlers that were recorded: a handler depends on something it
was not given: state kept at the top of a module, the environment, a file it reads.
Each CALL ran in a process of its own. Replay one alone to see its handlers' output:
kissly replay --data=../shop-test <reference>
```

Each difference says whether your handlers changed since it was
recorded, and the count splits the differences the same way. In a
test run, differences with the handlers recorded are the ones to look
at; after an edit, a record of before may differ because of it.

What your handlers print is not shown: replay the one named, alone,
to see it (`kissly replay --data=../shop-test 9c1d0e4f`). A record that cannot
be replayed (the table below) is skipped and counted, not an error.
A very busy server leaves some calls out of the file, and the counts
cannot include those. Its log says how many: `failure records: 12
dropped in one tick`.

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
   test run (`--development` makes it, and needs no `SECRET_KEY` and
   no `--address`), keeping every request (`--failures=calls`): the
   newest 4,096, or as many as `failures_max` in `.framework` says, at
   most 16,384:

   ```
   kissly build
   kissly start --development --port=3000 --data=../shop-test --failures=calls
   ```

   Before the next run, delete that folder (`rm -r ../shop-test`), and
   the next start makes it again.
2. Run your tests against it.
3. Replay them all, in the project, while the server
   runs or after it stops:

   ```
   kissly replay --all --data=../shop-test
   ```

4. Fail the test run when it exits with anything but 0.

`kissly dev` keeps every request too, so `kissly replay --all`
checks a session of clicking. Its file holds earlier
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
| `its inputs were not kept` | A production record without `--failures=inputs`: the request is not in it |
| `no CALL was sent for it` | It failed before your handlers were asked anything |
| `a worker's run is never replayed` | A worker reaches outside the server. Its record says why its run failed; the action it named, or its failure action, is replayed |
| `recorded in another protocol version` | Recorded by another version of the framework |
| `recorded with another registry of actions` | The project has gained or lost an action since: its numbers name other actions now |
| `its handler is native Zig` | A Zig handler is called with no request to record |
| `its frames do not match their checksum` | The record is damaged, or a running server wrote over it while it was read |

### What replay is, and is not

Replay runs your handlers as they are now, on the input they were given
then. When nothing in them changed, a `same` verdict says they depend
only on what they were given, and `different` that they read something
else: state kept at the top of a module, the environment, a file. When
you changed them, the verdict says whether the change changed this
answer: a regression check, not a reproduction.

It does not replay a worker's run, a sequence of requests, or the
request's HTTP bytes (the record holds what your handlers were given,
not the request as the browser sent it). It replays one trip whole: it
does not run one phase alone. To run a trip with an input you edit,
write it as text (above).
