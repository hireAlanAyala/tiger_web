# Decision: every project compiles its own server

**Date:** 2026-12-05. Replaces the plan `project-compile.md` and
Phases 3 and 4 of the plan `runtime-topology.md` (both deleted; their
history is in git).

## The decision

A project gets its own server binary, compiled from that project's
handlers. `tiger-web build` scans the handlers, writes one generated Zig
file, and runs the pinned Zig compiler on the framework source plus that
file.

**Why.** It is the only arrangement under which a mistake in a handler
is a build error and never something a request finds: a status no
`render` covers, a route that names no operation, a write in a read, a
worker with a route. The alternative, one prebuilt server that loads a
project's tables when it starts, gives that up.

**What it replaced.** From 2026-04-20 the CLI carried one prebuilt
server with the ecommerce shop compiled in. For any other project that
server was wrong: it filed writes under the shop's operation numbers,
dropped the write-ahead log entry, mapped the project's statuses to
`storage_error`, and created the shop's tables in the project's
database. The smoke test only checked that files existed, which is how
it went unnoticed. `zig build test-project` is the test that now holds
it: scaffold a project, add a handler with a status of its own, build,
run it with the real sidecar, and read the log.

## What is compiled in, and how the framework reaches it

The scanner writes `tigerweb/project.generated.zig`: `Operation` (with
`is_mutation`, `is_worker`, `from_string`), `Status`, the registry
checksum, the route table, the queries the server runs itself, and the
table of native Zig handlers. It imports only `std` and the project's
own native handlers. Its tables are functions that take the framework's
types (`src/framework/project.zig`), so the text is the same wherever
the project lives.

`src/app.zig` is the binding for any project. It knows no particular
one. The three kinds of project differ only in data:

| Project | Native handler table | Dispatch |
|---|---|---|
| No Zig code (a TypeScript project) | empty | every operation goes to the sidecar: one round trip where the query table has an entry, two where it does not |
| Native only (the shop in `src/`) | every operation | in process |
| Mixed | some | per operation (`try_dispatch`) |

### The module layout, and the five compiler rules behind it

Each rule was run as a small experiment (2026-12-04), not read from
documentation:

1. A module cannot import a file above its root file's directory.
2. A file cannot belong to two modules.
3. Two modules may import each other, and may share a directory as long
   as no file is in both.
4. Rule 2 is checked on every import a module's files mention, used or
   not.
5. Only the root module's tests run, and in a test binary
   `@import("root")` is the test runner.

What follows from them:

- A binary's root module holds the framework's files by path.
- The project is a module, `project`. Its files reach the framework
  through one named import, `host`: the root file of the binary it is
  compiled into, which declares `tiger_web`. The framework reaches the
  project only as `@import("project")`. No file of either side imports a
  file of the other by path.
- A project with no Zig code: the module's root is the generated file.
  A project with Zig code: the root is a hand-written `project.zig` at
  the top of the project (rule 1) that passes the generated names on.
- The shop's own tests need its files in a root module (rule 5), so
  they have a test binary of their own (`shop-test`) whose root is the
  shop's `project.zig` and whose `host` is the server, `src/main.zig`.

**Tried and dropped:** the framework as a module every binary imports by
name (TigerBeetle's `vsr` shape). Rules 4 and 5 make it cost a second
root file for every file that is both a binary's root and named by the
hub, and a rebuild of how the unit-test binaries run.

### What lives where

- `src/framework/`: takes a project only as a parameter. `zig build
  tidy` refuses an import that leaves the directory
  (`tidy_framework_imports`), with two named exceptions.
- `src/app.zig`, `src/state_machine.zig`, `src/trace*.zig`: the binding.
  They name the `project` module, so they are not in `src/framework/`.
- `examples/ecommerce-zig/`: the shop, the reference project
  (`project.zig`, `handlers/`, `message.zig`, `sql.zig`, `prelude.zig`,
  `fuzz_messages.zig`, `benchmark_load.zig`, its schema and what the
  scanner generates for it). Moved out of `src/` on 2026-12-05 (owner):
  nothing under `src/` is a project's.

## Getting a compiler and the source to the user

- **One build file for both builds.** `build_project.zig` builds a
  project's server and nothing else. The repository's `build.zig`
  imports it, and the CLI runs it as the build file on a user's
  machine, so a user's server is put together by the code CI tests.
- **The source the CLI carries is not a list.** `src/source_archive.zig`
  starts from the build file and the server's root and follows every
  import and embedded file, plus the SQLite directory. The proof that
  it is enough is `test-project`, which compiles a server from the
  unpacked archive.
- **On the user's machine** (`src/toolchain.zig`): the compiler, the
  unpacked source and the compiler's caches are under the user's cache
  directory (`TIGERWEB_CACHE` moves it, `TIGERWEB_ZIG` names a compiler
  already there). The compiler is downloaded from a mirror, else from
  ziglang.org (the mirror was unreachable on 2026-12-10); its hash is
  checked before unpacking, whichever source gave it. A test holds the
  sources and the hash table to `zig/download.sh`. Directories are
  unpacked beside their name and renamed, so one that exists is whole.
  The build cache is per machine, so a second project does not compile
  SQLite again.
- **`build` makes the server that ships, `dev` makes its own.** `build`
  compiles ReleaseSafe to `tigerweb/bin/tiger-web`; `dev` compiles Debug
  (every check on) to `tigerweb/dev/` and runs that. A plain `build`
  that left a Debug server to be deployed by mistake would be the wrong
  default, and `dev` must not replace the one that ships.

### Cost, measured

On an i7-14700K. Core count is not what limits it: SQLite is one C file
and Zig analyses a module on one thread.

| | Debug | ReleaseSafe |
|---|---|---|
| First build on a machine, empty caches | 11.7 s | 47.1 s |
| Rebuild after the generated file changes | 2.7 s | 16.1 s |
| Rebuild when nothing changed | 0.02 s | 0.02 s |

Everything on a new machine (download, check and unpack the compiler,
unpack the source, first optimized build): 63 s. The compiler is a
49 MB download, 340 MB unpacked. Rebuild time grows by about 4 ms per
TypeScript operation and 10 ms per native one in Debug (10 ms and 45 ms
in ReleaseSafe), measured up to 250 operations.

## The dev loop

`dev` runs the built server as a child process. After every rescan the
generated project file is compared byte for byte with the last one:

| Result | What happens |
|---|---|
| The same (a handler body changed) | restart the sidecar; the server keeps running |
| Different (operation, route, status, prefetch SQL) | compile; restart server and sidecar on the same port |
| Scan or compile failed | print it; restart nothing |

The scanner is deterministic, so there is no second notion of "did the
annotations change". `dev` stops when the server stops on its own: a
server that exits has found something wrong and is not restarted over.
The server prints its port when it is ready, always; that line is how
`dev` knows the shared memory exists.

## The operation list is a saved format

An operation's number is written into every log entry, where it says
which operation made the entry, and into every frame the server and
the sidecar exchange. If numbers moved, the log would name the wrong
operation for everything written before. So `tigerweb/operations.json`
is checked in and:

- Only grows. A number is never reused; an operation whose handlers are
  deleted stays in the registry and the enum, with no route and no
  handler, so it can never be dispatched. A rename is a new operation.
- New operations are numbered in name order. A number is two bytes
  (65,535 operations); one more is an error.
- A registry that cannot be read or is inconsistent is an error. Only a
  file that does not exist means "new project".
- `tiger-web build --check` fails if a build would change it.
- The sidecar's READY carries the registry checksum; a sidecar built
  from another registry is refused at pairing.

`is_mutation` is derived, not declared: an operation is a read only when
its `handle` names neither `db` nor `worker`. The server refuses writes
or dispatches returned for a read operation.

The log does not record which list wrote it, and does not need to.
Nothing the server reads back from the log depends on the number: an
entry holds the SQL that was run, and recovery finds the handler of a
pending worker dispatch by the worker's name. Only the inspection tool
(`replay.zig`) reads the number, as a label.

## One name, two programs

The user is handed one program, `tiger-web`: `new`, `build`, `dev`, and
the server's `start`, `trace`, `schema`, `benchmark`.

- The CLI holds no server. It carries the source servers are built
  from, so it cannot be folded into `src/main.zig` as first planned.
- The server's commands are passed on: the CLI replaces itself (`exec`)
  with `tigerweb/bin/tiger-web`, arguments unchanged. `tiger-web start
  ...` is then the same command line in a project directory and on the
  machine the built project is copied to.
- So this repository builds two programs of one name:
  `zig-out/bin/tiger-web`, the shop's server, which every test and
  benchmark here runs, and `zig-out/dist/tiger-web` (`zig build cli`),
  the one handed out.
- The config file is `.tigerweb`, the generated directory `tigerweb/`.

## Running the built server

Decided while making `start` work for a project (it had only ever run
under `dev`):

- **The server starts and supervises its sidecar.** What follows `--` is
  the sidecar's command; the server gives it two environment variables,
  `SHM` and `SOCK`, which the `.tigerweb` start hook is given under
  `dev` too (`dev` starts the server so, with the hook after `--`).
- **Shared memory is named by port** (`tiger-<port>`,
  `tiger-<port>-workers`), not by process id. One pair per port, and the
  next server on the port replaces it, so a killed server leaves nothing
  that grows.
- **The sidecar exits when its control socket closes.** A killed server
  leaves no process behind.
- **The write-ahead log is `<db>.wal`**, beside its database. A database
  that is not a file (`:memory:`, empty) is refused.
- **The socket is bound before shared memory is mapped,** a socket path
  that does not fit is refused, and a failed bind is fatal. A second
  server on the same port stops before it touches the first one's
  memory.
- **No shutdown procedure.** The server is crash-only; stopping it is
  killing it.
- The scaffolded `Dockerfile` packages a built project. io_uring is
  required, and the default container seccomp profile blocks it.

The page for users is `docs/guide/build-dev-deploy.md`.

## One round trip, kept

The one-round-trip path for TypeScript handlers had only ever run in the
simulation. Making it real showed that it skipped the handler's `route`
function. It was fixed without giving up the round trip:

- The combined call carries method and path; the sidecar runs `route`
  before `handle`. If the handler declines, the sidecar tries the other
  routes in the same call (`rerouted`, `route_declined`).
- What the server runs before `route` is a prediction. It sends the
  parameters it used; the sidecar compares them with what `route`
  returned and answers `rerouted` when they differ, which costs a second
  trip and never a wrong row.
- The scanner reads what `route` returns (a path parameter, a body
  field with its fallback, the zero id), so the server predicts right
  for the common shapes. A shape it does not follow takes two trips and
  the build says so.

Measured with the real TypeScript sidecar, 64 connections, ReleaseSafe:
reads 58k to 71k req/s, a create 52k, a transfer (two writes) 30k. The
write numbers are after the mutation turn
(`decision-mutation-turn.md`); before it they were higher and the
answers were wrong.

Other defects the same work found and fixed are in the commit history
of 2026-12-04 and 2026-12-05: tick pacing (99 req/s on one connection
since April), one request at a time per sidecar, lost updates, a failed
write answered 200, a failed prefetch query read as "no rows", a list
query capped at 18 rows, a sidecar restart crashing the server.

## The sidecar simulation tests a real project's server

`zig build test-sidecar` is compiled with the TypeScript example's
project file, the one `tiger-web build` writes and CI compares. No
native handlers, so the ordinary per-operation fork sends everything to
the simulated sidecar, and no schema is compiled in. The
`sim_force_sidecar_dispatch` switch is gone; with it went eleven tests
that used a path no server serves.

## Limits and open questions

Open work is in `docs/plans/todo.md` ("After the per-project compile"
and "Worker system"). The ones that are properties of this
design:

- **A server is built for a baseline CPU and an old glibc**, not for
  the machine that builds it (owner, 2026-12-05). TigerBeetle's
  `resolve_target`, copied into `build_project.zig`: `x86_64_v3+aes`
  (2013 and later) or `baseline+aes+neon`, and for Linux glibc 2.28
  (2018) or newer. `tiger-web build --cpu=native` (`-Dcpu=native`)
  builds for the building machine's CPU instead, for a server built
  where it runs. Measured with `zig build bench --release=safe` on a
  CPU with the SHA extensions:

  | Target | Session cookie check | get | update |
  |---|---|---|---|
  | baseline, glibc 2.28 (the default) | 615 ns | 2.04 µs | 3.27 µs |
  | native, glibc 2.28 | 209 ns | 2.03 µs | 3.26 µs |
  | baseline, static musl | 857 ns | 2.16 µs | 5.84 µs |

  The baseline costs 0.4 µs per request that carries a session cookie
  and nothing else: SHA-256 in software where the native build uses
  the CPU's SHA instructions. (The figures first recorded here, 1.5 µs against 7 to 9 µs, were Debug builds: `zig build bench`
  without `--release`.) musl was measured because it is what the
  compiler picks when no C library is named; its allocator costs a
  write 80 percent, hence the glibc pin.

  What would close the 0.4 µs without `native`, not built: the cookie
  check computes HMAC from the key every time, four SHA-256 blocks of
  which two depend only on the key. Keeping those two states from
  startup halves it in either build (569 to 300 ns baseline, 121 to
  79 ns native, the HMAC alone). Choosing the SHA instructions at
  run time would close the rest, and is a second code path that
  tests on this machine never take on the baseline side.
- **`dev` loses requests in flight on a rebuild,** and the port is
  closed for a moment between the two servers.
- **A migration saved under `dev` is applied at once,** as soon as it
  agrees with `schema.sql`: editing it afterwards is refused by the next
  start, and the development database is reset (`decision-database.md`).
- **macOS:** the build and the CLI are written for it; the per-project
  compile has only been run on Linux.
