# Every command and flag

<!-- Written by `./zig/zig build reference` from src/commands.zig,
src/cli_arguments.zig and src/server_arguments.zig. Do not edit: change
the flags or the help there, and build this page again. -->

`kissly` is one command line over two programs. The CLI is the
program that is handed out: it makes a project, builds it and runs it
while you write it. Every project gets a server of its own,
compiled by `kissly build`; the server's commands are passed on to
it, so they are typed the same way.

Below is what `kissly --help` prints, then each command's own
`--help` and its flags as the program parses them. On the machine a
site runs on there is only the project's server: its `--help` lists the
commands under "The project's server", in the same words. A flag is written
`--name` or `--name=value`, before the arguments that have no name.

```text
kissly: a web application from actions you write, on a server built for it.

Usage: kissly <command> [--option=value]

Write it
  new --ts <name>       Make a project, in TypeScript, or Zig with --zig
  dev                   Run it while you write: it builds at each save
  check [tests/a.test]  Test it: every tests/*.test and requests of its own,
                        or only the tests named
  repl empty < steps    Play steps of a test one by one, and see what
                        passes between the phases of each action
  reset                 Delete the development data, to begin again

When something fails, or is slow
  failures [<reference>]          List what failed, or show one
  replay <reference>              Run a failed request again; it changes no data
  trace --port=<n> --seconds=<n>  Say where a running server's time goes
  benchmark ... -- <program>      Time each action; say which got slower

Run it as a site: `build` on your machine, the rest on the server's
  build                                                Build the server to ship
  create  --data=<folder>                              Make a site's data, once
  start   --data=<folder> --address=<ip> [--port=<n>]  Run the server on it
  backup  --data=<folder> <file>                       Copy it, running or not
  restore --as=<site|trial> --data=<folder> <file>     Put a copy in its place;
                                                       the old is moved aside

kissly <command> --help  its options, an example, what its exit codes mean
kissly --version         which release this is, and of which commit
The guide is in every project: framework/guide/start.md
```

## The CLI

### `kissly new`

```text
kissly new: make a project

Usage:
  kissly new --ts <name>
  kissly new --zig <name>
  kissly new --rust <name>

Example:
  kissly new --ts my-app

Always given:
  --ts                The language of its actions: TypeScript
  --zig               Or Zig: working, not official (framework/guide/zig.md)
  --rust              Or Rust: working, not official (needs cargo)
  <name>              The folder to make, and the project's name

The files are the project's own from then on: nothing writes them again.

Exit 0: made. 1: refused, and nothing was made.
Guide: framework/guide/start.md, in the project
```

| Flag | Takes | When not given |
|---|---|---|
| `--ts` | nothing | off |
| `--zig` | nothing | off |
| `--rust` | nothing | off |

Arguments, in order: `<name>`.

### `kissly build`

```text
kissly build: build the server you ship, framework/bin/server

Usage:
  kissly build [options]

Example:
  kissly build

Options:
  --locked            Refuse to build when operations.json would change: it
                      keeps each action's number, which is in the saved data.
                      For CI, so that a new number is read before it is used
  --cpu=<kind>        baseline: runs on every machine of this one's kind.
                      native: made for this machine's processor, for a server
                      built where it runs (baseline)

Exit 0: built. 1: refused, and why is said. The server built before is left.
Guide: framework/guide/build-dev-deploy.md
```

| Flag | Takes | When not given |
|---|---|---|
| `--locked` | nothing | off |
| `--cpu` | `baseline` or `native` | `baseline` |

### `kissly dev`

```text
kissly dev: run the project while you write it: it builds at each save

Usage:
  kissly dev [options]

Example:
  kissly dev --port=3000

Options:
  --port=<n>          The port (a free one, which is said)
  --address=<ip>      Where it listens (127.0.0.1, which only this machine
                      reaches). For a phone on your network, or in a
                      container: 0.0.0.0
  --timeout=<n>       Stop after so many seconds (0: never)
  --run=<names>       Only for data that was put back as a trial: the
                      crons and workers to run, as `start --run`

Its data is there to be thrown away: `kissly reset` deletes it.

Exit 0: it was stopped, or its time was over. 1: refused, or its server ended,
and why is said.
Guide: framework/guide/build-dev-deploy.md
```

| Flag | Takes | When not given |
|---|---|---|
| `--address` | text | not set |
| `--port` | a number | 0 |
| `--timeout` | a number | 0 |
| `--run` | text | not set |

### `kissly check`

```text
kissly check: test the project: its tests, then requests of its own

Usage:
  kissly check [tests/<name>.test ...]
  kissly check --keep=tests/kept/<NNNN>_<name>.sql tests/<name>.test

Example:
  kissly check

With no test named, in this order:
  every test of tests/*.test
  audit.txt: the project's rules, and what reached each. Commit it
  workers.txt: what each worker's own code did, its service failing. Commit it
  the tests it found before, that you have not kept
      (framework/check/found/: keep one with mv to tests/)
  6,400 requests of its own. A mistake is kept as a test
  the tests of your functions (unit_tests in .framework): 5 minutes
The four in the middle only when every test passed. With tests named, only
those are played, on data made for them, and the two files are left alone.

Options:
  --keep=<file>       With one test named that passed: write the rows it left,
                      for a test to begin from (`from kept/<NNNN>_<name>.sql`).
                      NNNN is the newest migration's number. Never over a
                      file that is there, nor while a worker still runs

Results, failures and notes on tests: standard output. A refused test, and what
is said of the two files: standard error, with a last line of `check passed`,
`check failed` or `check refused`. A refused test does not stop the others. The
same code and tests give the same results. kissly dev shows what actions print.

In CI:
  kissly check && git diff --exit-code audit.txt workers.txt

Exit 0: every test passed, of both kinds, and no request of its own went wrong.
     1: a test or a request of its own failed, the build refused the project,
        a worker does not stop or sends a new idempotency key at each try,
        or audit.txt waits for you: grep "NOT ACCEPTED" audit.txt
     2: a test was refused (error[...]), or there is none.
Guide: framework/guide/testing.md
```

| Flag | Takes | When not given |
|---|---|---|
| `--keep` | text | not set |

Arguments, in order: `<tests>` (optional).

### `kissly repl`

```text
kissly repl: play steps one by one, and see what each action was given

Usage:
  kissly repl empty < <steps>
  kissly repl tests/<name>.test < <steps>

Example:
  kissly repl empty < steps.txt

Always given:
  empty               Begin as a test does: the database as the migrations make
                      it, at 2026-01-01 00:00 UTC or a first step `at ...`. A
                      first line `from kept/...` begins from kept rows
  tests/<name>.test   Play that test's steps first, then standard input's

The steps are a test's (framework/guide/testing.md), played by what plays a
test, on one server. Under a step its `->`, `given`, `shows`, `hides` and rows
may be left out: what is written is held to the step, what is not is printed.
`expect SELECT ...` with nothing under it prints its rows. After each step:
the rows each query of its prefetch read, its status, the writes it made,
the workers it asked for, the page's first line, and the workers that run.
A write is a statement that ran, not a row that changed. No worker's code
runs: `<worker> $id ends ...` says how one ends.

Lines that begin `->` or `given` are a test's: typed back under their step
they hold, and they are printed whole. When every step held, the last lines
say what `kissly check` would still fail the steps for as a test: a worker's
end with no `given`, a worker that still runs.

Standard input is a pipe or a file, read to its end first: there is no prompt
yet. A step on a page (`opens`, `clicks`, `types`, `sees`) is not played yet.
It stops at the first line it cannot play. The same steps and code print the
same output. What your actions print is not shown: kissly dev shows it. At
most 1,000 steps, a test's too; 80 lines printed under a step and 20,000 in
all, past which a step's own line and its status are printed alone.

Exit 0: every step was played, and all that was expected held.
     1: something expected did not hold, or an action gave no status.
     2: refused (error[...]): a line, a worker's end, or the command.
Guide: framework/guide/testing-repl.md
```

No flags.

Arguments, in order: `<start>`.

### `kissly benchmark`

```text
kissly benchmark: time each action under a program of yours

Usage:
  kissly benchmark --against=<commit | none> --rows=<backup file | none>
                   --rounds=<n> [--slower=<percent>] -- <program>

Example, the first time, and then against a commit:
  kissly benchmark --against=none --rows=none --rounds=3 -- node load.js
  kissly benchmark --against=9c5345c7 --rows=shop.backup --rounds=5
                   --slower=10% -- node load.js

Always given:
  --against=<commit>  The earlier version this folder is held against: a
                      commit of this folder, built beside it. none: this
                      version alone
  --rows=<file>       The rows it runs on: a file `kissly backup` made,
                      copied for each round. none: empty tables
  --rounds=<n>        How often the program is run for each version, 1 to
                      100. 5 say SLOWER or faster; 3 only when the two are
                      far apart; 2 never
  -- <program>        Sends the requests, and ends. In its environment:
                      ADDRESS (127.0.0.1:<port>) and DATABASE (the copy's
                      file, to read an id or a sign-in code from)

Options:
  --slower=<percent>  End with 1 when an action is slower by more than this
                      share of its earlier time, as 10%

The server runs on a copy, as a trial: no cron and no worker runs, nothing
is sent outside, your data is not written, and the copy is deleted after.
An action's time is the server's own, from taking the request up to its
answer. A verdict takes 1,000 requests of the action in each round.

Exit 0: said, and nothing is slower than --slower.
Exit 1: an action is slower than --slower.
Exit 2: refused, or an action with enough requests was not judged (`cannot
        say`), or its rounds are further apart than --slower: in a script,
        not a pass.
Guide: framework/guide/benchmark.md
```

| Flag | Takes | When not given |
|---|---|---|
| `--against` | text | required |
| `--rows` | text | required |
| `--rounds` | a number | required |
| `--slower` | text | not set |

Arguments, in order: `<program>`.


## The project's server

### `kissly create`

```text
kissly create: make a site's data, once

Usage:
  kissly create --data=<folder>

Example, on the machine the site runs on:
  kissly create --data=/var/lib/shop

Always given:
  --data=<folder>     The folder to make: on a disk of this machine, and
                      outside the project. The folder it is in is there

It never writes in the place of a database that is there.

Exit 0: made. 1: refused, and nothing was changed.
Guide: framework/guide/on-the-internet.md
```

| Flag | Takes | When not given |
|---|---|---|
| `--data` | text | required |

### `kissly start`

```text
kissly start: run the server on a site's data

Usage:
  kissly start --data=<folder> --address=<ip> [options]

Example, for a site made with `kissly create --data=/var/lib/shop`:
  kissly start --data=/var/lib/shop --address=127.0.0.1 --port=3000

Always given:
  --data=<folder>     The site's data, made once by `kissly create`
  --address=<ip>      Where it listens. Recommended: 127.0.0.1, behind a proxy
                      on this machine. In a container: 0.0.0.0
  SECRET_KEY          In the environment: 32 bytes, kept for the site's life.
                      `openssl rand -hex 16` makes one

Options:
  --port=<n>          The port (3000)
  --log=<level>       What is logged: warn, info, debug or trace (info)
  --failures=<what>   What is kept of a failure: failures, inputs, or calls,
                      which keeps what did not fail too (failures)
  --workers=<n>       Processes that run workers, 1 to 16 (6)
  --development       For data to be thrown away: needs no key and no address,
                      and shows failures on the page. Never where people reach
  --pack=<address>    The bucket for people's files, if the project keeps any:
                      https://<endpoint>/<bucket>
  --pack-hour-site=<size> --pack-hour-person=<size> --pack-hour-strangers=<size>
                      How much may be added in an hour: by everyone, by one
                      person, by all who are not signed in. Always given, all
                      three, if the project keeps files
  --pack-delete-days=<n>  How many days a deleted file's bytes are kept, always
                      given if the project deletes any: at least the age of the
                      oldest backup you would put back
  --run=<names>       For a trial (`restore --as=trial`) alone: the crons and
                      workers it runs, with commas. Without it, none
  Seldom: --trace --trace-max=<size>, --sidecar=<path>,
          --clock-is-right=<YYYY-MM-DD> (framework/guide/build-dev-deploy.md)

Exit: it runs until it is stopped. 1: refused, and nothing was changed.
Every missing thing is said at once.
Guide: framework/guide/on-the-internet.md
```

| Flag | Takes | When not given |
|---|---|---|
| `--address` | text | not set |
| `--port` | a number | 3000 |
| `--log` | `warn` or `info` or `debug` or `trace` | `info` |
| `--trace` | nothing | off |
| `--trace-max` | text | not set |
| `--sidecar` | text | not set |
| `--data` | text | not set |
| `--development` | nothing | off |
| `--pack` | text | not set |
| `--pack-delete-days` | a number | not set |
| `--pack-hour-site` | a size, as `256MiB` or `1GiB` | not set |
| `--pack-hour-person` | a size, as `256MiB` or `1GiB` | not set |
| `--pack-hour-strangers` | a size, as `256MiB` or `1GiB` | not set |
| `--clock-is-right` | text | not set |
| `--run` | text | not set |
| `--failures` | `failures` or `inputs` or `calls` | `failures` |
| `--workers` | a number | 6 |

### `kissly trace`

```text
kissly trace: say where a running server's time goes

Usage:
  kissly trace --port=<n> --seconds=<n> [--file-max=<size>]
  kissly trace <file>.json

Example, with a server on port 3000 (ask it for the slow page meanwhile):
  kissly trace --port=3000 --seconds=30

Always given:
  --port=<n>          The port of the running server
  --seconds=<n>       How long to trace, 1 to 3600. Ctrl-C ends it earlier

Options:
  --file-max=<size>   The most the trace's file may take, as 100kb or 1gb: the
                      trace ends when it is full (50mb)
  <file>.json         A trace made before, to say it again of

The file is made in the server's folder, trace-<time>.json. What is printed:
each stage of each action, with its count, total, median, p99 and longest, then
the slowest single ones.

Exit 0: said. 1: refused, or the file is no trace.
Guide: framework/guide/build-dev-deploy.md, "Profiling actions"
```

| Flag | Takes | When not given |
|---|---|---|
| `--port` | a number | not set |
| `--seconds` | a number | not set |
| `--file-max` | text | not set |

Arguments, in order: `<file>` (optional).

### `kissly reset`

```text
kissly reset: delete the development data, to begin again

Usage:
  kissly reset

Example, in the project:
  kissly reset

Deleted: every row, and the files people added. `kissly dev` makes a new
database. The folder is the one `data` names in .framework, or the project's.
A site's data is refused, and so is a database that does not say which it is.

Exit 0: deleted, and each file is named. 1: refused, and nothing was deleted.
Guide: framework/guide/build-dev-deploy.md
```

No flags.

### `kissly backup`

```text
kissly backup: copy a site's data to a file, with the server running or not

Usage:
  kissly backup --data=<folder> <file>

Example, for a site made with `kissly create --data=/var/lib/shop`:
  kissly backup --data=/var/lib/shop /var/backups/shop-monday.db

Always given:
  --data=<folder>     The site's data
  <file>              The file to make: never one that is there

The copy is of one moment, is read through before it has its name, and only its
owner may read it.

Exit 0: made. 1: refused or failed, and there is no such file.
Guide: framework/guide/on-the-internet.md
```

| Flag | Takes | When not given |
|---|---|---|
| `--data` | text | required |

Arguments, in order: `<file>`.

### `kissly restore`

```text
kissly restore: put a backup in the data's place, with the server stopped

Usage:
  kissly restore --as=site --data=<folder> <file>
  kissly restore --as=trial --data=<folder> <file>

Example, for a file `kissly backup` made:
  kissly restore --as=site --data=/var/lib/shop /mnt/backups/shop.db
  kissly restore --as=trial --data=/var/lib/shop-try /mnt/backups/shop.db

Always given:
  --as=site           This database is the site from now on. It erases the
                      files that are deleted, on the days of the start
  --as=trial          A copy to look at, while the site runs on. It runs no
                      cron and no worker, but the ones a start names
                      (start --run=<names>), and never erases a file that
                      the backup names, nor one that was added before now
  --data=<folder>     The site's data, or a new folder for a trial
  <file>              The backup

There is no default: only you know which it is.

What was there is moved aside, into a folder beside it: nothing is deleted.
Workers that had not finished in the backup are named, and not run.

Exit 0: in place. 1: refused, and why is said. One that was stopped half way is
ended by the command a start then says, and a server does not start before.
Guide: framework/guide/on-the-internet.md
```

| Flag | Takes | When not given |
|---|---|---|
| `--as` | `site` or `trial` | not set |
| `--data` | text | required |

Arguments, in order: `<file>`.

### `kissly failures`

```text
kissly failures: list what failed, or show one by its reference

Usage:
  kissly failures [options] [<file>] [<reference>]

Example, in the project:
  kissly failures

Options:
  <reference>         The one a failure's page and log line give, or its first
                      8 digits or more: that one, in full
  --data=<folder>     A site's data (the project's own)
  <file>              A record's own file, as --export makes
  --calls             List the requests that did not fail too, when they are
                      kept: under dev, and with start --failures=calls
  --call=<n>          Of the reference, only its call <n>, from 1
  --export-text=<file>  Write one call and its answer as text, to read, edit
                      and give to replay. It holds what the person sent
  --export=<file>     Copy the reference's records to a file, to keep

It only reads: beside a running server too.

Exit 0: said, and none is an answer. 1: refused, and why is said.
Guide: framework/guide/failures.md
```

| Flag | Takes | When not given |
|---|---|---|
| `--calls` | nothing | off |
| `--call` | a number | not set |
| `--export` | text | not set |
| `--export-text` | text | not set |
| `--data` | text | not set |

Arguments, in order: `<file>` (optional) `<reference>` (optional).

### `kissly replay`

```text
kissly replay: run a failed request again, on the code as it is now

Usage:
  kissly replay [options] [<file>] [<reference>]
  kissly replay --all [--data=<folder>]

Example, with a reference that `kissly failures` gave:
  kissly replay 3f9a0c51

It says whether your actions answer as they did, and what differs. It changes
no data: no database is opened and no worker is run.

Options:
  <reference>         The failure's, or its first 8 digits or more
  --data=<folder>     A site's data (the project's own)
  <file>              A record's own file; or a call as text, which
                      `failures --export-text` makes; or a folder of texts
  --all               Every request that is kept, each in a process of its own
  --call=<n>          Of the reference, only its call <n>, from 1
  --handlers=<command>  What runs the handlers. The program gives it itself

Exit 0: every answer is the one recorded. 1: one differs. 2: refused, or
nothing could be replayed. Of a text whose `answer` was taken out: 0, they
answered; 1, they refused it.
Guide: framework/guide/failures.md
```

| Flag | Takes | When not given |
|---|---|---|
| `--handlers` | text | not set |
| `--call` | a number | not set |
| `--all` | nothing | off |
| `--data` | text | not set |

Arguments, in order: `<file>` (optional) `<reference>` (optional).
