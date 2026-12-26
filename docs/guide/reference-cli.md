# Every command and flag

<!-- Written by `./zig/zig build reference` from src/cli_arguments.zig
and src/server_arguments.zig. Do not edit: change the flags or the
help there, and build this page again. -->

`tiger-web` is one command line over two programs. The CLI is the
program that is handed out: it scaffolds a project, builds it and
runs it in development. Every project gets a server of its own,
compiled by `tiger-web build`; the server's commands are passed on to
it, so they are typed the same way.

Each program's help is below as `--help` prints it, then each
command's flags as the program parses them. A flag is written
`--name` or `--name=value`, before the arguments that have no name.

## The CLI

```text
Usage:
  tiger-web new --ts <name>                      Scaffold a TypeScript project
  tiger-web build [--check] [--cpu=native] <path>
                                                 Scan, generate, compile the server
  tiger-web dev [--port=N] [--timeout=N] <path>  Build + server + sidecar + watch + reload

  In a project that has been built, the commands of its server
  (tigerweb/bin/tiger-web), which this program passes on to it:
  tiger-web start | trace | schema | failures | replay | benchmark
                                                 [their own arguments]
  `failures` and `replay` only read: with no build, they go to the server
  `dev` runs. `replay` runs the handlers with the TypeScript SDK's command
  unless given --handlers=<command>.
```

### `tiger-web new`

| Flag | Takes | When not given |
|---|---|---|
| `--ts` | nothing | off |

Arguments, in order: `<name>`.

### `tiger-web build`

| Flag | Takes | When not given |
|---|---|---|
| `--check` | nothing | off |
| `--cpu` | `baseline` or `native` | `baseline` |

Arguments, in order: `<path>`.

### `tiger-web dev`

| Flag | Takes | When not given |
|---|---|---|
| `--port` | a number | 0 |
| `--timeout` | a number | 0 |

Arguments, in order: `<path>`.

## The project's server

```text
Usage:
  tiger-web start     [options] [-- sidecar-command...]
  tiger-web trace     --max=<size> :<port>
  tiger-web schema    --db=<path> reset
  tiger-web failures  [--calls] [--call=<n>] [--raw | --export=<file>]
                      <db> [<reference>]
  tiger-web replay    --handlers=<command> [--call=<n>]
                      <db or record file> [<reference>]
  tiger-web replay    --handlers=<command> --all <db or record file>
  tiger-web replay    --handlers=<command> <file>.json
  tiger-web replay    --handlers=<command> <folder>
  tiger-web benchmark [options]

Runtime commands:
  start      Run the server. The command after -- is the sidecar's: the
             server starts it, supervises it and starts it again
    --port=<n>           The port to listen on (3000)
    --db=<path>          The database file (tiger_web.db); its log and
                         failure record are kept beside it
    --sidecar=<path>     The Unix socket sidecars connect to, for a
                         sidecar started by something else
    --workers=<n>        Worker processes started with the command
                         after --, 1 to 16 (4); none for a project
                         with no worker
    --failures=<n>       Slots of the failure record, each one
                         failure (256, at most 16384; 0 keeps none)
    --failures-inputs    Keep each failure's CALL and answer, the
                         user's input with them
    --failures-calls     Keep every CALL a sidecar answered, not only
                         failures (implies --failures-inputs)
    --failures-on-page   Show a failure's record on its page. For
                         development: never on a server users reach
    --log-debug          Log debug messages too
    --log-trace          Log each request's timings (needs --log-debug)
    --log-quiet          Log only warnings and errors
    --trace              Trace from the start until the bound, to a
                         file named as the trace command's is (below)
    --trace-max=<size>   The trace file's bound, needed with --trace
                         and only with it, as the trace command's --max
  trace      Attach to a running server, capture a Chrome Tracing file
             of at most --max=<size> (50mb, 1gb; at least 1kb): the
             server writes trace-YYYY-MM-DD-HHMMSS.json, the time it
             began, in its working directory, never over another,
             and stops at the bound
  schema     reset: delete the database --db names, every row of it, and
             what its log holds. The next start makes a new one. Its
             tables are made and changed by start, from the migrations
             the server was built with
  failures   The failure record beside <db> (<db>.failures; a path with
             .failures in it, one moved aside too, is read as given):
             every failure, newest first, and with --calls every call
             recorded too (--failures-calls); with a reference (8 to 32
             of its hex digits), its records in full, one per CALL
             (--call=<n>: CALL n's only); --raw writes one record's
             CALL then its answer to stdout (--call=<n> picks it when
             there are several); --export=<file> copies its records to
             a new file of the same format, which failures and replay
             read as given; --export=<file>.json writes one record's
             CALL as text to read and edit, with the answer the record
             holds (--call=<n> when there are several). Only reads:
             safe beside a running server
  replay     The project's handlers, as they are now, given a record's
             CALLs again (every CALL of the reference, or --call=<n>):
             what they print, then whether they answer as recorded,
             and what differs. Opens no database, applies nothing,
             runs no worker. --handlers is the shell command that runs
             them (tiger-web replay gives the TypeScript SDK's). Exit
             0: every answer the recorded one; 1: one differs; 2:
             refused, or the handlers could not answer. --all: every
             record that can be replayed, oldest first, each CALL in
             a process of its own, the handlers' output held back;
             a line for each CALL that differs or is not answered
             in 10 s (its process killed), then the counts
             (replayed, same, different, skipped and why). Exit 2
             also when nothing could be replayed. <file>.json: the
             CALL a text says (failures --export=<file>.json, edited
             or not), checked as outside input, encoded and given to
             the handlers: what they print, then their answer
             decoded, and, when the text carries an answer, whether
             it is that one, byte for byte, and what differs. Exit
             0: the same answer (with none to compare: they
             answered); 1: another (with none: they refused it, a
             handler threw or the SDK's limits); 2: the file was
             refused, or the handlers could not answer. <folder>:
             every file named *.json in it, in the order of their
             names, each checked first, then each in a process of its
             own, the handlers' output held back: a line for each
             (same, different and what differs, or not compared: it
             carries no answer), then the counts. Exit 0: every
             answer the same; 1: one differs, or is not given in
             10 s; 2: a text was refused, or none carries an answer
  benchmark  Closed-loop HTTP load test; emits latency percentiles + throughput
    --port=<n>           The port of the server to load (3000)
    --connections=<n>    Connections held open (128)
    --requests=<n>       Requests sent in all (100000)
    --ops=<mix>          The actions and their weights
                         (create_product:80,list_products:20)

Development commands (via zig build):
  zig build test       Simulation tests (correctness)
  zig build unit-test  Unit tests
  zig build bench      Primitive + pipeline benchmarks
  zig build scan       Validate handler annotations
  zig build fuzz       Fuzz testing
```

### `tiger-web start`

| Flag | Takes | When not given |
|---|---|---|
| `--port` | a number | 3000 |
| `--log-debug` | nothing | off |
| `--log-trace` | nothing | off |
| `--log-quiet` | nothing | off |
| `--trace` | nothing | off |
| `--trace-max` | text | not set |
| `--sidecar` | text | not set |
| `--db` | text | `tiger_web.db` |
| `--failures` | a number | 256 |
| `--failures-inputs` | nothing | off |
| `--failures-calls` | nothing | off |
| `--failures-on-page` | nothing | off |
| `--workers` | a number | 4 |

Everything after `--` is the command that runs the sidecar.

### `tiger-web trace`

| Flag | Takes | When not given |
|---|---|---|
| `--max` | text | required |

Arguments, in order: `<target>`.

### `tiger-web schema`

| Flag | Takes | When not given |
|---|---|---|
| `--db` | text | required |

Arguments, in order: `<action>`.

### `tiger-web failures`

| Flag | Takes | When not given |
|---|---|---|
| `--raw` | nothing | off |
| `--calls` | nothing | off |
| `--call` | a number | not set |
| `--export` | text | not set |

Arguments, in order: `<db>` `<reference>` (optional).

### `tiger-web replay`

| Flag | Takes | When not given |
|---|---|---|
| `--handlers` | text | not set |
| `--call` | a number | not set |
| `--all` | nothing | off |

Arguments, in order: `<path>` `<reference>` (optional).

### `tiger-web benchmark`

| Flag | Takes | When not given |
|---|---|---|
| `--port` | a number | 3000 |
| `--connections` | a number | 128 |
| `--requests` | a number | 100000 |
| `--ops` | text | `create_product:80,list_products:20` |
