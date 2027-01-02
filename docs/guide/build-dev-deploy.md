# Build, develop and deploy a project

New here? Start with [Your first app](your-first-app.md).

Kissly is one program, `kissly`. Everything on this page is a command of
it; typed alone, it lists them.

Every project has its own server. `kissly` does not contain a
server: it compiles one for your project, from your handlers. That is
why a mistake in a handler (a status no `render` covers, a route that
names no action, a write in a read) is a build error and not
something a request finds later.

## Get `kissly`

```
curl -fsSL https://kissly.dev/install | sh
```

It works from the first release, 0.1.0, on. It downloads one program of 12 MB from
[our releases](https://github.com/hireAlanAyala/kissly/releases), compares
its SHA-256, and puts it in `~/.local/bin`, without `sudo`. It changes no
other file, and says what is missing: that folder on your `PATH`, or
Node.js. Read it first if you like: a browser shows it at that address.

| To | Type |
|---|---|
| Update it | The same line again. It says from which version to which. Each project names the version it is built with (`version` in `.framework`, below), so it moves when you say |
| Have another version | `curl -fsSL https://kissly.dev/install \| KISSLY_VERSION=0.1.0 sh` |
| Have it in another folder | `curl -fsSL https://kissly.dev/install \| KISSLY_DIR=/opt/bin sh` |
| Remove it | `rm -r ~/.local/bin/kissly ~/.cache/kissly`: the program, and what it downloaded and built. Your projects stay |

It needs Linux with glibc 2.28 (2018) or newer, which Alpine does not have,
and a PC's processor of 2015 or later (AVX2) or a 64-bit ARM one with AES: a
Raspberry Pi 5, not a 4. On another machine it says so and changes nothing.

## Start a project

```
kissly new --ts myapp
cd myapp
kissly dev
```

That is all a fresh clone of a project needs too: `dev` and `build`
install the project's packages with npm when they are missing, or not
the ones `package-lock.json` names, and write everything they generate.
Every command works from any folder inside the project, and every path
you give one counts from the project's own folder: the nearest one,
going up, with a `.framework` file in it.

`new` writes:

| File | What it is |
|---|---|
| `src/*.ts` | Your actions: `route`, `prefetch`, `handle`, `render` each. The build looks for them here, and in `plugins/` |
| `plugins/<name>/` | Not written by `new`. Whole features you copied in, each with its actions and tests ([Plugins](plugins.md)). In a project in Zig, the build reads them as it reads `src/` |
| `schema.sql` | Your tables, as they are now. It makes a new database |
| `migrations/0001_initial.sql` | How a database gets there: the same first tables. Every later change is a new file ([Change a table](changing-a-live-site.md#change-a-table)) |
| `.framework` | Five settings, one `key = value` a line. `version` is the version of `kissly` the project is built with: another one refuses to build it, and says both, so two people on one project never build it differently without knowing. To move to a newer one, write its version here. `data` is the folder of the development database, the project's own if absent: `dev` runs on it, `failures` and `replay` read it, and `reset` deletes what is in it. `failures_max` is how many failures a server keeps ([When something fails](failures.md#what-is-kept-and-how-much)); it is read at each start. `body_max` is the most bytes of a request's body, and of the data a `route` returns, from 1,024 to 65,535 (4,096 if absent). A longer request body is answered with a page that says it is too large and names the limit, before any of your code runs (`failures.md`, "A request that is too large"); a longer route's data fails the request at the `route` that returned it. Each byte more costs memory per connection and per request in flight; it takes effect when the server is next built (`build`, or `dev` started again). `unit_tests` is the command that `kissly check` runs for the tests of your functions ([Where a test goes](testing.md#where-a-test-goes)); without the line, `check` says that none is named. A value that is not a number in the range stops the build. So does any other key, a key given twice, or a line that is neither `key = value`, blank, nor a `#` comment, with the line it is on |
| `AGENTS.md` | How to work on the project, for an agent that writes it with you: how careful it should be (the level, which it asks you for), which page to read when, and how the code is written. It is yours to change; no later `kissly` touches it |
| `framework/guide/` | This guide, as it is for the version you run. Every build brings it up to date, and git and the container's image leave it out. Keep no notes of your own there: the next build deletes any `.md` file in it that is not a page of the guide |
| `Dockerfile`, `.dockerignore` | A container image for the built project (see Deploy) |
| `package.json`, `tsconfig.json`, `.gitignore` | The usual |
| `package-lock.json` | The exact packages the project runs on (tsx 4.22.5, TypeScript 5.9.3, Node's types, and what they need, down to esbuild), the ones the framework's own tests passed with. `npm install` installs those and no newer ones. Commit it. The framework's own package, `kissly`, is in it as the folder `framework/node`: `kissly` writes that folder at each build, from itself, and npm only links to it. To move to newer packages, change the versions in `package.json` and run `npm install` |

`npx tsc --noEmit` checks your project's types, once `kissly dev` or
`build` has run in it: they write the framework's package. The build itself does not check types. A project
made before `@types/node` was in the scaffold's `package.json` needs it:
`npm install -D @types/node@22.19.17`.

## Node.js

Your handlers run in Node.js, 22 or later. The system's own package is
often older, and `kissly` then stops and names the version it found. The
makers' own build of the newest 22, for a PC (for a 64-bit ARM machine,
write `arm64` for `x64`), checked and put in `/usr/local`:

```
mkdir node22 && cd node22
curl -fsSLO https://nodejs.org/dist/latest-v22.x/SHASUMS256.txt
grep 'linux-x64.tar.xz$' SHASUMS256.txt > wanted
curl -fsSLO https://nodejs.org/dist/latest-v22.x/$(cut -d' ' -f3 wanted)
sha256sum -c wanted && sudo tar -xJf node-v22*.tar.xz -C /usr/local --strip-components=1
node --version
```

There every user finds it, and a systemd service too. A version manager
(nvm, fnm) puts it in your own home folder, where a service does not.

## On Windows or a Mac

Kissly runs on Linux. On Windows use WSL 2; on a Mac, a Linux virtual
machine ([OrbStack](https://orbstack.dev) or
[Lima](https://lima-vm.io)). Everything on this page is then typed in
Linux. This is expected to work and has not been tried on every such
machine yet. Five rules:

- **Keep the project in Linux's own file system**: `~/myapp`, not
  `/mnt/c/...` or your Mac's home folder. Linux is not told of a file
  saved in a shared folder from the other side, so `dev` would not see
  your change, and a database there is not safe. `dev` stops with a
  message when the project is in one. Your editor opens the project from
  the other side: `code .` in WSL, `\\wsl$` in Explorer. A network folder
  (NFS, SMB) has the same two faults, and `dev` does not refuse it.
- **WSL 2, not WSL 1.** `wsl -l -v` says which you have.
- **Not in a Docker container with Docker's defaults**: they block
  io_uring, which the server cannot do without. `dev` says so and stops.
  [In a container](#in-a-container) has the option that allows it.
- **Open the `localhost` address `dev` prints.** A browser does not keep
  the visitor's cookie over plain HTTP from any other address, so nobody
  stays signed in there.
- **Ubuntu or Debian, not Alpine**, which does not have the C library
  (glibc) that `kissly` needs.

## Develop: `kissly dev`

```
kissly dev [--address=<ip>] [--port=<n>]
```

Without `--port` it takes a free one, another at each start. Without
`--address` only your own machine reaches it, and it says so. To look at a
page on your phone, or to run `dev` in a container, give
`--address=0.0.0.0`: everybody on your network then reaches it, at your
machine's address. Signing in works only at `localhost`, as a browser keeps
no cookie from another address without https.

Installs the project's packages if they are missing, builds the server, starts it, and watches `src/`, `plugins/`, `assets/`,
`schema.sql` and `migrations/`. The server makes the database's tables
when it starts. The server is started as a deployed one is (below): it starts
the process that runs your TypeScript (the sidecar) and, in a project with workers,
2 worker processes, and starts each again when it dies.

It prints its address, `listening on http://localhost:38211`,
once a page can be served. After a saved file it says `rebuilt`,
once that serves. Between the save and that line a page
opened is the failure page, which loads the page by itself once the saved
code runs. If the handlers do not start, or are not
ready after 10 seconds, it says so and goes on watching: save a fix.

What a saved file causes depends on what changed:

| You changed | What happens | How long |
|---|---|---|
| The body of a handler | The server replaces the sidecar and the worker processes: it kills each, and starts it again at once with the new code. The server keeps running. A request waiting on the sidecar at that moment gets the failure page (nothing was changed); a worker that was running ends `"no_answer"` and its failure action runs ([workers](workers.md)); nothing is run again | about a second |
| The page's own code: `on…`, `{{ }}`, a `<script type="kissly">` | As the body of a handler: the server keeps running and nothing is compiled | about a second |
| The name of an action's file, or of a function under an annotation | As the body of a handler: the server keeps running and nothing is compiled | about a second |
| A file of `assets/` | As the body of a handler: the server keeps running and nothing is compiled | about a second |
| An action, a route, a status, or the SQL of a `prefetch` | The server is compiled again; server and sidecar are restarted on the same port | about fifteen seconds, in a small project too |
| Something that does not scan or compile | The error is printed. What was running keeps running | |
| A handler file that does not load (a package that is not installed, code outside its functions that throws, a syntax error the scan does not see) | The error is printed once, with your file and line ("When the sidecar cannot load your handlers", below), and `dev` says that your handlers did not start. The server starts the sidecar again, waiting a little longer each time, up to 5 seconds; saving the fix starts it at once | |
| `schema.sql` or a file of `migrations/`, and the two agree | The server is compiled again and restarted, and applies the new migration as it starts | about fifteen seconds, in a small project too |
| One of them only | The error says what the other lacks. What was running keeps running, and the database is not touched | |
| A migration that was applied already | The server refuses to start and says why. `dev` waits for the next save: put the file back, or reset the database | |

**The pages that are open are drawn again** after each save, in every tab:
each becomes what a reload would show, and keeps what was typed, the focus
and the scroll. A changed stylesheet is swapped in place. There is nothing to
write for it, and a site you deploy has none of it.

- A page is asked for once, by its address, as a reload does. No action is
  ever sent again.
- Code that runs in the page (`on…`, `{{ }}`, a script of `assets/`) cannot be
  swapped. When it changed, the page is loaded again if nothing was typed. If
  something was, the page says that it is out of date and waits for you.
  Code that only moved to other lines is no change.
- What was typed stays in the field it was typed in, found by its id, or by its
  name where that is the only one. When no field is surely the same, the
  page stays as it was and names the field: give it a name or an id.
- An open `<dialog>` or `<details>` stays open.
- A page that cannot be drawn after the save stays as it was, and says why at
  its foot.
- While `dev` is stopped, the page says that it is not answering, and goes on
  asking. It is drawn again when `dev` is back.
- Reload these yourself: a page that is the answer of a form sent without an
  action, and every page of a project whose pages have no code of their own.
  `dev` says so of the second when it starts. Reload too for changed
  attributes of `<html>`, or a stylesheet moved to the other side of a `<style>`.

Across a server restart the database and its write-ahead log are kept,
and logged-in sessions survive if `SECRET_KEY` is set. Requests in
flight are lost.

The server `dev` runs is a Debug build with every check on, kept in
`framework/dev/`. It is never the one you ship.

Run `kissly check` beside it when you like, for as long as you like.
A file saved while your tests run is built and served at once. The tests
go on with the code they began with.

## Build: `kissly build`

```
kissly build
```

Installs the project's packages if they are missing, scans the actions
in `src/`, writes the generated files, and compiles the server
you ship to `framework/bin/server` (optimized, assertions on). When a
handler breaks one of the framework's rules, the build stops before it
compiles anything and says where, why and what to write instead, once
for each mistake: [What the build says when it refuses a
project](build-errors.md).

A stylesheet, a font or an image goes in the project's `assets/`
directory and is compiled into the server too: [A project's own
files](assets.md).

What it writes:

| | Commit it? |
|---|---|
| `operations.json` | **Yes.** It gives each action the number that is stored in the write-ahead log. It only grows; a number is never reused, and a renamed action is a new one |
| `framework/` | No, nothing in it: every build writes all of it again. The `.gitignore` of a new project leaves it out |

`kissly build --locked` fails if the build would add to
`operations.json`, and writes nothing. Run it in CI, so that a change to the
numbers always arrives as a diff someone reviewed: when it fails, run
`kissly build` and commit the file.

### The first build on a machine

The first build downloads the Zig compiler (49 MB, 340 MB unpacked,
checked against a known hash before it is unpacked) and compiles
everything: 1 to 7 minutes, and it says so before it begins. The compiler
comes from a mirror, or from ziglang.org when the mirror
cannot be reached; the hash is the same either way. After that nothing
needs the network. A build with nothing changed takes a second. When an
action or the tables changed, `dev` takes some seconds and `build` one or
two minutes, on a small rented machine: `build` compiles the whole server
again, to make it fast. Each of `dev`, `build` and `check` has a first time.

While it works, a command says so, on standard error:

```
working: compiling the server, 10 s so far
working: compiling the server, 40 s so far
done: compiled the server in 62 s
```

A step is first said after 10 seconds and then every 30, so a build with
nothing changed says none of it. The last line of a build that went well is
`built framework/bin/server`.

At a terminal the same words have colours, and one line that moves says what is
going on and for how long. `NO_COLOR=1` takes the colours away, and `TERM=dumb`
gives a terminal what a pipe gets.

**Compiling needs about 1.2 GB of memory**, free or as swap. The build
looks before it starts. With less it warns and goes on; with so little that
it has to fail, it stops, and says what it found and how to add swap. On a
machine too small for it, build elsewhere and copy the project: the site
itself needs a fraction of that.

| | |
|---|---|
| Where it is kept | `$XDG_CACHE_HOME/kissly`, or `~/.cache/kissly` |
| `KISSLY_CACHE=<dir>` | Keep it somewhere else |
| `KISSLY_ZIG=<path>` | Use a Zig you already have instead of downloading. It has to be the exact version the build expects, and the build says so if it is not |

## Run the built server

A site's data is in a folder of its own, outside the project: a
deployment replaces the project, and a database inside it goes with it.
The running server does not notice: it holds the old file open, answers
every request as saved, and loses all of it when it stops. Make the
folder once, in the project directory:

```
kissly create --data=/var/lib/shop
```

That makes the folder, when the one it is in is there, and a database in
it from `schema.sql`. Only the user who ran the command can read them.
Then, each time, with the site's key in `SECRET_KEY` ([how to make one](on-the-internet.md#3-the-secret-key)):

```
kissly start --address=127.0.0.1 --port=3000 --data=/var/lib/shop
```

`--address` is who can reach the server: 127.0.0.1 is this machine alone, for
a proxy on it, and what we recommend ([Which address](on-the-internet.md#which-address)).
A start has no default for it, nor for `--data` and the key: without one of
them it says which are missing, and does not start.

A start never makes a database. A disk that is not mounted, a name typed
wrong and a deleted file are each a refusal, and not a new, empty site.
It gives an older database the migrations it lacks, each said as it is
applied ([Change a table](changing-a-live-site.md#change-a-table)).
Both, and `schema.sql`, are compiled into the server. `create` says the
start command for your folder when it is done.

`create` and `start` refuse a folder where the data would be lost, and
say why:

- one inside the project;
- one in memory (`tmpfs`: `/tmp` on many machines, `/dev/shm`);
- one on a network or shared file system (NFS, SMB, FUSE, a folder of
  the machine your virtual machine runs on): SQLite's locks do not hold
  there;
- one in a container's own files (overlayfs) and not on a volume: they
  are deleted with the container;
- one this user may not write in, or whose database files are another
  user's. A volume that another user owns and this one may write in, by
  its group, is taken. Where the
  folder's parent is root's, as `/var/lib` is, let root make it first:
  `sudo install -d -m 700 -o "$(id -un)" /var/lib/shop`.

A database that is in such a place already is not moved by hand: make a
backup of it, and restore that into the right folder
([Backups](#backups)).

`create` run a second time refuses, and changes nothing. One that was
stopped in the middle left no database: run it again.

`create`, `start`, `backup`, `restore`, `reset` and `trace` are commands of your project's server.
`kissly` passes them on to `framework/bin/server`, so on a machine
that has only the built project you run that file with the same
arguments.

Build again after `kissly dev` and before `kissly start`: `dev`
writes the same generated files for its own server, and `start` refuses
a server that is not of the files beside it.

- Options come before the other arguments, in every command:
  `failures --calls 3f9a0c51`, not the other way round.
- Without `--data`, `failures` and `replay` work on the project's own
  data: the folder that `data` names in `.framework`, or the project's own
  folder. `reset` works on that one only. `create`, `start`, `backup` and `restore` are
  always told the folder.
- One server runs on a database. A second is refused while the first
  runs, by a link, another mount or another container on the same volume
  too, so stop the old one before you start the new one.
- The server starts the process that runs your handlers itself, the
  sidecar, and starts it again if it dies. It runs `node`, the one on its
  `PATH`, in the project's folder, and gives it the environment the
  server was started with.
- To start a sidecar yourself, under a debugger or in a language of your
  own, give the server `--sidecar=<path>`, the socket it is to listen on:
  it then starts none. What such a program says to the server is described
  in the framework's source, in `docs/internal/sidecar-protocol.md`.
- In a project with workers the server also starts worker processes,
  6 unless `--workers=<n>` (1 to 16) says otherwise; 2 under `dev`. A worker process runs one
  worker at a time and no request handler ([below](#worker-processes)).
- A handler that never returns (a loop that does not end) is given 5
  seconds. Then the server kills that sidecar, with everything it
  started, and starts another. The request, and any other
  waiting on that sidecar, gets the failure page saying nothing was
  changed. Under `dev` the same happens.
- A sidecar that exits before it has connected (no `node` on the
  `PATH`, handlers that do not load) is started again after a
  wait that doubles each time, up to 5 seconds.
- The server takes its first visitors when your handlers are ready: who
  comes before is held, and gets the page. When none is ready 30 seconds
  after the start (migrations not counted; a fixed limit), the server ends,
  with what the handlers said as its last words. With `--development` it
  answers as soon as they failed, or after 10 seconds, and its pages say
  why.
- It prints `listening on 127.0.0.1:3000` when it takes visitors, whatever
  `--log` says: a script that deploys can wait for that line.
- One server has a port, whatever its address: a second on the same port of
  another address is refused.
- `SECRET_KEY` is 32 bytes of your own. The server does not start
  without it, nor with the key of `kissly dev`, which is in our
  source. With `--development`, for data to be thrown away, none is
  needed.
- Your handlers and workers do not get `SECRET_KEY`: in them
  `process.env.SECRET_KEY` is `undefined`, under `dev` and `replay`
  too. It is the server's
  alone, because any code that has it, a package you install included,
  can sign in as anyone. They get every other variable the server was
  started with. When your application needs a key of its own, to sign a
  link or call a payment service, give it another name (`LINK_KEY`,
  say) and another value.

What the server keeps in the folder. The names are its own, and no
option changes them:

| | |
|---|---|
| `site.db` | The database (with SQLite's own `site.db-wal`, `site.db-shm`) |
| `site.db.wal` | The server's write-ahead log, beside its database. Saved work of your workers is in it that is nowhere else |
| `site.db.wal.aside-...` | Entries the server took out of its log at a start: the database did not hold what they record (the server had died in the middle of a request, or the database was put back from an older backup), or the end of the log could not be read. Kept for you to read. The server never reads them |
| The table `framework_log`, in `site.db` | One row, the server's own: which log belongs to this database, and how far the work of workers is saved. Your handlers cannot read or change it: every name that begins with `framework_` (in any case) is the framework's. SQL of a handler, a worker or a prefetch that names one fails as SQL that cannot be run (the request gets the failure page, a worker's query fails), and the build stops at SQL it can read that names one. The build refuses a `schema.sql` or a migration that does |
| The table `framework_data`, in `site.db` | One row, the server's own: whether `dev` made the database, to be thrown away, or it is a site's. `kissly reset` reads it |
| The tables `framework_migrations` and `framework_schema`, in `site.db` | The server's own as well: which migrations were applied, and the tables as the last one left them |
| `site.db.rescued-<time>` | What a server saved, written out because its files were taken away. A start refuses until it is restored |
| `site.db.replaced-<time>/` | What was in the folder before a restore, whole |
| `site.db.restore-from`, `.restoring`, `.restored`, `.rescuing`, `.overwritten`, `.creating` | There while a command is at work, or because it was stopped. The next start, or `create`, says what to do |
| `site.db.failures` | The newest 256 failures, each under the reference its failure page shows: why it failed and, with `--failures=inputs`, what the handler was given. Its whole size (130 MB at 256) is reserved on the disk at start, and only when 64 MB stay free after it: with less, the server says so and the site runs without a record. Under `dev` it takes disk only as records are written. `failures_max` in `.framework` sets how many, 0 none. `dev` keeps every call, not only failures, in 4,096 (`--failures=calls`). Read it with `kissly failures --data=/var/lib/shop`: [When something fails](failures.md) |
| `/dev/shm/framework-<port>`, `framework-<port>-workers` | Memory shared with the sidecar, about 11 MB. One pair per port: the next server on the port replaces them |

**Stopping it.** Send it SIGTERM, as `systemctl stop` and `docker stop`
do. It takes no new caller, answers the requests it holds, for at most
5 seconds, and stops. A second SIGTERM, or SIGINT (Ctrl-C), stops it at
once. Either way it then kills the processes it started, each with
everything that one started.

Nothing that is saved depends on the stop. The server writes nothing as
it stops, and a start is the same after a stop, a kill or a power cut:
what it had answered is on disk, and the start picks up from the log.
So killing it (SIGKILL) is always safe, and only costs the answers of
the requests it held. The processes it started then notice their socket
close and exit, all but one stuck in a handler that never returns.

| What the server holds at a stop | What it gets |
|---|---|
| A request that has arrived, or is arriving | Its answer, if it is done within the 5 seconds |
| A connection kept open with no request | Closed after 100 ms. A request that comes on it before then is answered |
| A live page | Ended. The browser opens it again, on the next server |
| A worker that is running | Cut off, as at any stop: it ends `"no_answer"` ([why](workers.md#how-a-run-ends)) |
| Someone who calls after the stop was asked | Refused at once. A proxy tries again until the next server is there ([On the internet](on-the-internet.md)) |

Whatever stops it must wait longer than 5 seconds before it kills:
systemd waits 90 by default and `docker stop` 10.

**A new version, and going back.** Keep a folder for each version. The
site's data is in none of them:

1. Copy the project to a new folder, and run `kissly build` there.
2. If the version has a new migration, make a backup ([Backups](#backups)).
3. Stop the old server and start the new one from the new folder, with
   the same `--data`.

To go back, start the old version from its own folder. The old program
in the new folder does not do: it and the handlers beside it are from
different builds, and every page fails. A new version that did not
start changed no table: migrations are applied last, after your handlers
have loaded. If the new version ran and changed the
tables, the old one does not start on them: in the old version's folder,
restore the backup, and then start.

Do not build in the folder a running server was started from. It goes on
until one of its processes has to be replaced, and then every page fails
until you restart it.

**No file of these is yours to delete, move or copy.** A saved row may
be in any of the database's files and in no other, and SQLite reads
whatever file it finds beside a database, another database's too.

### Worker processes

`--workers=<n>` takes 1 to 16; more of them run more workers at once, and take
more memory. One worker's first run needs a free process, its second leaves one
free, and each after that two. So one busy worker runs 4 times at once in the 6,
and another worker still finds a process:

| `--workers` | One worker alone runs |
|---|---|
| 1 or 2 (`dev` has 2) | once at a time |
| 3 or 4 | 2 at once |
| 5 | 3 at once |
| 6, the default | 4 at once |
| more | all but two |

When no process is free a run waits, the oldest first, and its `// timeout` does
not count yet. Three services that do not answer can hold every process at once.
More processes do not change that; a short `// timeout` does.

A run that fails keeps its process. One that the server stopped is replaced with
a fresh one.

### Backups

```
kissly backup --data=/var/lib/shop /mnt/backups/shop-2026-12-27.db
```

One file, with every row that was saved when it was made. Make it while
the site runs or not: saves go on beside it. It is written to
`<file>.unfinished`, read through, and only then given its name, so a
file with a backup's name is a whole one. It is never written over a
file, and only you can read it. A backup that was killed leaves its
`.unfinished` file, and the next one to the same name begins it again.

- Keep it on another disk, and copy it to another machine. On the site's
  own disk it is gone with it, and there it needs 64 MB more than its own
  size.
- Make one before you start a version that has a new migration.
- Where a timer runs it, give each a name of its own, and look at the
  exit code: 0 is a backup, 1 is none.

**To put it back,** stop the server, and:

```
kissly restore --as=site --data=/var/lib/shop /mnt/backups/shop-2026-12-27.db
```

Then start it as you always do.

**`--as` is always given: `site` or `trial`.** A backup names the files of
the site it was made of, and a copy does not know whether that site runs
still. Only you know, so nothing chooses for you: without the word,
`restore` refuses and says what each means.

- `--as=site`: this database is the site from now on.
- `--as=trial`: a copy to look at, while the site runs on. It runs no
  cron and no worker, so it charges no card and sends no mail
  ([below](#what-a-trial-does-not-run)). And it never erases a file that
  the backup names, so what the site had then is safe from it, in the
  site's bucket too.

`restore` reads the file through first. One that is damaged, not a site's, or
from a newer version of your project is refused, and nothing is changed.
Then what is in the folder now is moved aside together, into
`site.db.replaced-<time>` in it, and the backup is put in its place.
Nothing is deleted. That folder is a site's data like any other: you can
restore from its `site.db`, or read its failures. It is no part of the
site any more: keep it, or delete it whole.

Stopped half way, by a power cut or by you, a start refuses and says the
command that ends it, with the word of the copy that waits. Give it with
the other word, and the copy is told that one: the word you type is the
word the database has.

Know this of the site that comes back:

- **Everything saved since the backup is not in it.** A file that was
  deleted since is shown again.
- **A file that was added and deleted since the backup stays in the
  bucket.** No row of the backup knows it, so nothing erases it. The same
  holds for what was added before the restore and never saved.
- **Workers that had not finished are not run.** The backup knows only
  that they had not finished then. One may have done its work a minute
  later, and running it again would charge a card twice. The restore says
  how many there were and of which kind, as `2 workers had not finished:
  charge_card 2`; look at each. No failure action runs for them. The files
  they were given are still in the bucket, for the days of
  `--pack-delete-days` from the first start (with `0`, they are erased
  then): the database that was replaced may name them, and you may put
  that one back. An application that deletes no file keeps them.
- **The files the backup knows as deleted are erased on your days, from
  the first start** ([Files](files.md), "Deleting a file"). A database
  put back with `--as=trial` erases none that the backup names.
- **A trial's backup, put back as the site, never erases what was
  deleted on the trial** of the files from before the trial. `restore`
  says that the backup is a trial's, and how many files that is.
- **Set the machine's clock right first.** `restore` counts from the
  newest file the backup names when the clock is behind it, and says so.
- Somebody whose sessions you ended since the backup is signed in again.
  Start with another `SECRET_KEY` to sign everybody out.
- A site's crons run, as in any start. A trial's do not.

To try a new version on real data, restore a backup into a folder of its
own, as a trial, and start on that:

```
kissly restore --as=trial --data=/var/lib/shop-try /mnt/backups/shop-2026-12-27.db
```

**Give the trial a bucket of its own** (`--pack=`), never the site's: do
not copy the site's start line whole. The trial's rows name the site's
files. Started with the site's bucket by mistake, a trial erases none of
the files its backup names, however long it runs, and every start warns
that it is a trial. A file that the site adds after the backup is not
safe from a trial in its bucket: a trial that is sent its name can save
it, delete it and erase it. What the trial adds itself goes into the
bucket it was started with, and stays there when the trial ends. With a
bucket of its own the trial shows no file of the site's: its pages are
tried with files that are added to it.

**A file deleted on a trial is not erased**, when it is from before the
trial: it is shown no more, and its bytes stay. If the site itself was put
back with `--as=trial` by mistake, its days do not hold until you say
`site`: stop it, `kissly backup`, then `kissly restore --as=site` from
that backup. What was deleted in between is never erased.

**A copy placed by hand is taken for the site.** A backup that is put in
a folder with `cp`, or a copy of the data's folder, says nothing of what
it is, and a start on it is a start of the site. With the site's bucket
it erases files that the site still shows: what the site added in the
hours before the copy was started, and whatever is deleted on the copy.
No start notices it. `kissly restore` is the only way to make a copy
that is safe to start. Its crons and workers run too, as the site's.

SQLite's own copy (`sqlite3 ... ".backup ..."`) can be restored too. It
does not say which workers had not finished.

A checkpoint from the `sqlite3` tool beside a running server
(`PRAGMA wal_checkpoint(TRUNCATE);`) needs `.timeout 5000` before it.
Without it the tool does not wait for the server's reads, and on a busy
server it mostly answers `1|...`: not done, and nothing harmed.

### What a trial does not run

**A trial runs no cron and no worker.** Only a worker reaches outside,
so a trial charges no card and sends no mail, whatever keys it was
given. `restore` names them, and every start says it.

An action that asks for a worker is saved, as on the site. The worker is
not run. Its failure action is told at once: `ended: "no_answer"`, and
`reason` says that this is a trial. The log has one line for it. So a
trial's rows say "no answer" for payments that nobody tried: a trial is
not the place to read what happened.

To run one, stop the trial and name it at the start:

```
kissly start --address=127.0.0.1 --port=3001 --data=/var/lib/shop-try --run=send_code
```

- `--run` takes crons and workers by name, with commas between. There is
  no word for all of them: each name is a service that the trial needs a
  test key for.
- It holds for that start. Start again without it, and nothing runs.
  Nothing waited meanwhile, so nothing of before is sent.
- A worker that you name runs with the keys in its environment. With the
  site's key it charges real cards.
- Name workers first, and act by hand. Name a cron last, and alone: it
  runs at once, on rows as old as the backup. What was due then is due
  now, though the site has done it since.
- On the site's own database `--run` is refused: a site runs everything.

What it does not hold back: a page's own script, and a payment form of
the provider's, call from the browser of whoever looks at the trial.
With the site's `SECRET_KEY`, every real person's cookie is good on it.

A site that was put back as a trial by mistake stops charging and
mailing, and its pages still work. Every start says that it is a trial.
Stop it, `kissly backup`, then `kissly restore --as=site` from that
backup.

### When the database is taken away under a running server

Somebody deletes the file, moves the folder, or puts another database in
its place. The server sees it within a hundredth of a second. It answers
nothing more, writes every row it saved into a new file in the folder,
`site.db.rescued-<time>`, and stops. It says the one command to give,
and so does every start until it is done. It writes the word as
`--as=<site|trial>`, because only you know what this database is. Here it
is the site again:

```
kissly restore --as=site --data=/var/lib/shop /var/lib/shop/site.db.rescued-20261227-120503-041
```

With no room for that file it does not stop, since it has the only copy.
It says why, and tries again until there is room. **Do not kill it then**
(`kill -9`): the rows are gone with it. An init system that kills a
service that does not stop (`TimeoutStopSec` of systemd) does the same.

What it cannot save:

- **A file copied over the database while the server runs** (`cp backup.db
  /var/lib/shop/site.db`). The rows are written over where they are.
  The server stops when it sees it, a start refuses, and your last backup
  is what you have. A copy as large as the database, or larger, may not be
  seen at all. Use `restore`, which refuses while a server runs.
- A server killed in the same moment as its files went.
- A backup copied by hand beside an old `site.db-wal`: SQLite takes
  the rows of the one into the other, and no start can tell. `restore`
  does not leave one there.

### When it refuses to start

It says why, and changes nothing. No answer
to it is to delete a file.

| It says | What it is |
|---|---|
| there is no secret key, it is the one of `kissly dev`, or it has not 32 bytes | [The secret key](on-the-internet.md#3-the-secret-key) |
| the folder the server was started in is not a built project's, or the framework's package is not installed in it | The server starts your handlers from there. `cd` to the project first, or give it `WorkingDirectory=` |
| there is no `node`, or it is too old | The server's own `PATH` counts, which for a service is not your terminal's. [Node.js](#nodejs) |
| the folder is not there, or there is no database in it | The disk is not mounted, or `--data` is wrong. For a new site: `kissly create` |
| the database is gone, and files of it are still there | Something deleted or moved `site.db` alone. [Restore](#backups) your last backup |
| what was saved is in another file | The database was taken away under a running server, which wrote every save to that file. Restore it: the message has the command |
| a server is still writing what was saved | The same, and it is not done. Wait, and do not kill it |
| a server was killed while it wrote what was saved | Restore your last backup. If the database was only moved, restore that file |
| the database was written over while a server ran on it | Restore your last backup |
| a restore was stopped before it was done | Give it again: the message has the command |
| the database is empty | Something cut the file. Restore your last backup |
| the folder is inside the project, in memory, on a network file system, or in a container's own files; it cannot be written, or its files are another user's | A place where the data would be lost ([Run the built server](#run-the-built-server)) |
| the disk is almost full, or is full | A start needs 64 MB free. Nothing is wrong with the database: make room (`df -h` shows what is free), and start again |
| the database is locked by another program | The `sqlite3` tool with a transaction open, or a backup being made. It names the program when the system says which |
| this user may not write it | The files are another user's, or the disk is read-only |
| the database is damaged | The disk changed a part of the file, or a program wrote over it. Restore your last backup |
| the file is not a database | Another file is in its place, or its beginning was written over |
| the database is in use by another server | It names the server's process. Stop that one first |
| the database has another name too | The file has a second hard link. A program that opens the other name does not see every saved row |
| the disk failed | The system could not read or write the file, which says nothing of the rows in it |

### When it stops saving

A running server that cannot save goes on answering pages. A request
that would save gets the failure page, which says that nothing was
changed and that trying again can work. The server says once what is
wrong, and saves again by itself: do not restart it.

| It says | What to do |
|---|---|
| the disk is almost full | Fewer than 64 MB are free. Make room (`df -h` shows what is free). It saves again at 128 MB |
| a save found no room on the disk | The system says there is room, and the save got none: a quota, usually. One save is tried again after a second, then after longer waits, up to a minute |
| the database is locked by another program | End what that program does there; it is named when the system says which. The site stood still for one second, once |
| the last save is ahead of the clock | See below |

A worker's result, and a cron's run, that could not be saved are kept,
and saved when it can. If the server is stopped before that, the
worker's failure action runs with `"no_answer"`.

### When it cannot write its log

`site.db.wal` holds what every worker was asked and how it ended. When a
write to it fails for another reason than a full disk, the site goes on, and
**no worker's work does until you restart the server**: an action or a cron that
asks for a worker is refused, no worker starts, and no result is saved. None is
lost: the restart ends each once. A worker that ended meanwhile counts as cut
off, and its failure action runs.

Watch the server's output for `write failed`, `handle refused: no log` and
`running without the log since op ...`. Mend the disk and restart. Every later
start says `log gap`: entries of that time are missing, none of them a worker's.

After a power cut the last seconds of what was saved may be gone, and of the
workers asked for in them nothing runs, not even their failure actions. A
[cron that looks for rows that hang](workers.md#who-tries-again) finds them.

### When the clock is wrong

The time of a save never goes back. So when the last save is more than
an hour ahead of the clock, one of the two is wrong, and the server
saves nothing until it is known which. It shows both times.

- **The clock is wrong**: set it (`timedatectl` shows it). The server
  saves again by itself.
- **The clock is right**, and it was wrong when that save was made: start
  the server again with `--clock-is-right=` and today's date in UTC, as
  the message shows it. New saves then have the right time. Rows that
  were saved with the wrong one keep it.

The option holds on that day only, so one that is left in your start
command does nothing on the next.

A clock that goes forward by more than an hour is not stopped: a machine
that was paused does that, and is right. The log says it.

It starts only on a database that has the tables it was built for
([When the server refuses a
database](changing-a-live-site.md#when-the-server-refuses-a-database)), and
on a database and a log it can show to belong together. It refuses
when:

- the file at the log's path is not a log;
- it is a log that another version of the server wrote, in a format
  this one does not read (the message gives both version numbers): the
  version that wrote it can still start on it;
- the log is another database's, or the database has never had a log
  and one is there (one of the two files came from another
  deployment);
- the database and the log began together and went separate ways (one
  of them was put back from a copy and used, then the other was put
  back).

To go on with every row of the database and a new log, restore the
database into its own place: `kissly restore --as=<site|trial>
--data=/var/lib/shop /var/lib/shop/site.db`, with `site` when this
database is the site from now on and `trial` for a copy to look at.
The files that are there are kept beside it.
Workers that had not finished do not run again, and no failure action
runs for them.

It does start, and says so in its log output, when the log is only
short: missing its end after a machine failure, or missing what it
could not write while the disk was full
([When it cannot write its log](#when-it-cannot-write-its-log)).

### When the sidecar cannot load your handlers

The sidecar runs the JavaScript `kissly build` made of your files, each
file by itself, in `framework/run/`. It loads it when it starts, before it
answers anything, and exits saying what is wrong when it cannot. An error
names your own file and line all the same.

| The sidecar says | Because |
|---|---|
| `error[handlers_unbuilt]: the project has not been built here` | There is no `framework/handlers.generated.ts`, or no JavaScript |
| `error[handlers_stale]: what was built here is not whole` | A file in `framework/` is not as the build left it: a copy that was cut short, or an edit there |
| `error[handlers_stale]: a handler file was moved or deleted since the last build` | A file the last build bound a function in is gone |
| `error[handlers_stale]: a function was renamed since the last build, or is no longer exported` | The function the last build bound is not in its file |

Building again binds the functions as the files are now, or says what
it cannot bind.

A handler file that does not load is said as the build says what it
refuses ([build errors](build-errors.md)): what went wrong, your file and
line, why, and what to do.

```
error[handlers_threw]: a handler file threw as it loaded: Error: DATABASE_KEY is not set
  --> src/mail.ts:12:30
   |
12 | if (key === undefined) throw new Error("DATABASE_KEY is not set");
   |                              ^ thrown here
   |
   = why: code outside a file's functions runs once, as the file loads, before any request is answered; what it throws stops all your handlers
   = help: give it what it needs (an environment variable, a file), or move it into the function that uses it
```

What is thrown and is no `Error` (`throw "no key"`) carries no line: the
file is named.

A generated table that is not as `kissly build` writes it is
`error[handlers_stale]: what was built here cannot be used`, with the
reason. `framework-replay` loads the same file, and stops with
the same lines.

The server starts the sidecar again for as long as it does not start. It
says why once, not at each start: again whole when the reason changes,
and otherwise in one line a minute, with the file and line and how many
starts failed. So the end of a log tells why no page is served. When Node
does not get as far as the sidecar (the server was not started in the
project's folder, or `node_modules` is not there), it is Node's own error,
`Cannot find module`, at each start.

What your code may count on:

- Every import is a file of the project or a package, as the build
  checks. `npm` packages are loaded by Node as they are, so a package must
  hold JavaScript: one that is TypeScript alone is refused by name.
- `tsconfig.json`'s options that change what code does
  (`experimentalDecorators`) hold for what runs, as they do for your tests.
- No TypeScript is loaded while the site runs. A program your worker starts
  itself (`fork("job.ts")`) has to load its own.

A server that people reach says the reason at the first failure, and tries
again for 30 seconds. Then it stops, and its last words name the reason
again.

## Deploy

To put a site on a server of your own, step by step:
[Putting a site on the internet](on-the-internet.md). This section is what
that rests on.

What has to be on the machine that runs it: the project directory after
`kissly build` (the server in `framework/bin/`, the rest of
`framework/`, your `src/`, `node_modules/`, `.framework`), and Node 22, as `node`
on the `PATH` of the user that runs it. Not `kissly`, and not the compiler.

The rules today:

- **The server runs on any 64-bit machine of its architecture from
  the last ten years.** It is built for a baseline CPU (x86-64 with
  AVX2 and AES, 2013 and later; or 64-bit ARM), not for the machine
  that builds it, and on Linux it needs glibc 2.28 (2018) or newer. So
  it can be built on a laptop or in CI and copied to the server.
  Alpine is the exception: it has no glibc.
- **`kissly build --cpu=native`** builds for the CPU of the
  machine doing the build instead. Checking a session cookie gets
  faster (0.6 µs to 0.2 µs per request where the CPU has SHA
  instructions); nothing else changes measurably. Such a server may
  stop with an illegal instruction on any other machine: use it only
  when you build where you run.
- **The server needs io_uring.** Linux 5.5 or newer, and not blocked by
  the container runtime.
- **Serve it over HTTPS, with a proxy that passes `Host` on.** The
  session cookie is `Secure`: over plain HTTP a browser keeps it only
  for `localhost`. A write from another site is refused, and for a
  browser that does not send `Sec-Fetch-Site` the server compares the
  request's `Origin` with its `Host`, port included: a proxy that
  rewrites `Host` to its upstream (nginx's default; `proxy_set_header
  Host $http_host;` keeps it, port and all) makes those browsers'
  writes refused. `X-Forwarded-Host` is never
  read.

### A proxy in front

A live page is one response that stays open, and each update is
written to it when it happens. What the proxy has to do, measured with
Caddy 2.11 in Chromium, Firefox and WebKitGTK:

- **Pass the response on as it is written.** Caddy does, with its
  defaults, with compression (`encode gzip`) and over HTTP/2: an update
  was on the page a few milliseconds after the server wrote it. Caddy's
  `response_buffers` holds the whole response: the page then shows
  nothing new until the response ends, after ten minutes. nginx
  needs `proxy_http_version 1.1;` (see "Behind a proxy" in
  `live-partial-updates.md`).
- **Speak HTTP/2 to browsers**, which Caddy does over HTTPS without
  being told. Over plain HTTP/1.1 a WebKitGTK browser (GNOME Web)
  shows an update only when the next bytes arrive: the next update
  or the stream's next heartbeat.
- **Let it hold the slow and the idle clients.** The server has 128
  connections, and ends one that makes no progress: a request that has
  not arrived whole in 20 seconds, an answer read at less than 16 KiB
  in 30 seconds, a connection with nothing on it for 620 seconds.
  When all are taken and somebody waits, the one idle longest is closed
  for them, never a live page or a request being answered. A proxy keeps
  thousands of clients at little cost and passes on whole requests, and
  only it can tell them apart: count connections by address there.
- **Its idle connections need no setting.** Caddy keeps one for 2
  minutes and nginx (with `keepalive` in the `upstream`) for 60
  seconds, both less than the server does, so the proxy ends it and no
  request meets a connection that is closing. If yours keeps them for
  over 10 minutes, shorten that.
- **Nothing is needed for many tabs.** A visitor has four live pages
  at a time, whatever the protocol: a fifth tab loads, shows the page
  as it was, and asks again until another is closed.

### In a container

The scaffolded `Dockerfile` packages a built project:

```
kissly build
docker build -t myapp .
docker run --rm -v myapp-data:/data myapp ./framework/bin/server create --data=/data
docker run -p 127.0.0.1:3000:3000 -v myapp-data:/data -e SECRET_KEY=<32 bytes> \
    --security-opt seccomp=unconfined myapp
```

- The image starts the server with `--address=0.0.0.0`, every address of the
  container, or the published port would reach nobody. Who reaches it from
  outside is `-p`'s to say: `127.0.0.1:3000:3000` is this machine alone, for a
  proxy on it. **`-p 3000:3000` opens it to everybody, past `ufw`**: Docker
  sends a published port's traffic around it
  ([Docker's page](https://docs.docker.com/engine/network/packet-filtering-firewalls/#docker-and-ufw)).
  Before Docker 28, other machines on the same local network could reach a
  port published to 127.0.0.1 too.

- `--security-opt seccomp=unconfined` is needed because Docker's and
  Podman's default profile does not let a container use io_uring.
  Without it the server says so and exits. A profile that allows
  `io_uring_setup`, `io_uring_enter` and `io_uring_register` is the
  narrower way to do the same.
- The database and its log are in `/data`. The first `docker run`
  makes them, once, on the volume `myapp-data`; a container started without
  that volume is refused, and does not begin an empty site.
- The server applies the migrations an older database lacks when the
  container starts.

## Move to a newer Kissly

Put the new `kissly` in the place of the old one, and write its version
in `.framework`: until you do, it refuses to build the project, and says both
versions. Then, in the project, run `kissly build` and `kissly check`.
The build brings its own `kissly`, and refuses what your handlers may
no longer say.

It does not read the files `new` once wrote for you, and one of them may
start the server with a flag that is gone. Make a new project beside yours
and compare these, and `AGENTS.md`, `.gitignore`, `.dockerignore` and
`tsconfig.json`:

```
kissly new --ts ../fresh
diff ../fresh/Dockerfile Dockerfile
diff ../fresh/.framework .framework
```

A start command you wrote yourself, such as a
[systemd unit's](on-the-internet.md#4-run-it-with-systemd), is compared
with the one in the guide. A server that needs an option it was not given
says which, and does not start: try it before you replace the site's.

## Other commands of the server

| | |
|---|---|
| `kissly failures [--data=/var/lib/shop] [<reference>]` | The failures the server kept, newest first, or one in full by its reference ([When something fails](failures.md)) |
| `kissly create --data=/var/lib/shop` | Make a site's database, once ([Run the built server](#run-the-built-server)) |
| `kissly reset` | Delete the project's development data: every row, the log and the files people added. `dev` makes a new one. It takes no folder, and it asks the database what it is: it deletes one that `dev` or `start --development` made. A site's is refused, whatever folder `.framework` names: one that `create` or `restore` made, or that a server ran on without `--development`. So is one that does not say, as those made before 2026-12-28 do not: delete such files by hand, once |
| `kissly trace --port=3000 --seconds=60` | Trace the running server on port 3000 for a minute, then say where the time went ([Profiling actions](#profiling-actions)) |
| `kissly trace <file>.json` | Say it again of a trace made before |
| `kissly start --log=debug ...` | Log more: `warn` (warnings and errors), `info` (what it does without the flag), `debug` or `trace` (how long each request took) |

## Profiling actions

When a page or a save is slow, trace the server while it is asked for, and
read which part of the work took the time. In the project directory, with the server
running, as `kissly start` or `kissly dev` runs it (`dev`'s server is the slower of the two, so
compare its times with each other only):

```
kissly trace --port=3000 --seconds=60
```

Open the slow page a few times. After the seconds given, an hour at most,
the trace ends and is read; Ctrl-C ends it sooner. It also stops when its
file has reached 50 MB, or the size that `--file-max` gives. What is printed
looks like this (three lines of it):

```
kind     handle_pending create_product  count     400  total     20.311 ms  median   0.026 ms  p99   0.279 ms  longest   1.113 ms
slowest    1.113 ms  start 13003540 us  handle_pending create_product
bound    not reached: --file-max was 52428800 bytes
```

A `kind` line is one stage of one action, the most time first. The stage
says where to look:

| Stage | What took the time |
|---|---|
| `handle_pending` | Your handlers, `handle` and `render`, with the way to the sidecar and back. The sidecar runs one request's at a time, so the wait for another's is in it too |
| `route_prefetch_pending` | Your `route` or `prefetch`, when the server has to ask the sidecar for it. It has no action's name: which one it is, is not known yet |
| `execute_route_prefetch` | The queries that `prefetch` asked for: look at their SQL and the table's indexes. For an action that writes, the wait for the write before it too |
| `execute_writes` | The writes of `handle`, and their commit |
| `render` | The server making the answer from your page. It is short |

What a trace does not hold: the queries of a `prefetch` that the server
runs without asking the sidecar, and the time a request waits before the
server takes it up. So when an action is slow and no line here is, time its
queries. A request that failed is counted, with the time until the
server gave up on it.

- **Do not add the totals up.** Requests are served side by side, so
  their times overlap.
- **A `slowest` line's start** is that span's `"ts"` in the file: search
  for the number to see what the server did around it.
- **The lines are text.** `kissly trace <file>.json | grep
  create_product` is one action's; the file is the one named in the
  first line, and stays where the server was started.
- The file is in the Chrome Tracing format. To see the spans drawn on a
  line of time, open it in a viewer such as <https://ui.perfetto.dev>.
- A server that `kissly dev` started is a Debug build, slower than the
  one you ship. Measure the one `kissly build` made.

### Find the slow function

When `handle_pending` takes the time, Node's own profiler names the
function. On your machine, with `kissly dev` running:

1. `pkill -USR1 -f framework-sidecar.js` lets a profiler reach the process
   that runs your handlers. Nothing restarts. It reaches every Kissly
   project of yours that runs, so stop the others first.
2. In Chrome open `chrome://inspect`, choose `inspect` under
   `framework-sidecar.js`, and record in the Performance tab.
3. Do the slow thing many times, stop the recording, and look for your
   files' names.

For one recorded request, slow by itself:

```
NODE_OPTIONS=--cpu-prof kissly replay <reference>
```

It writes two `.cpuprofile` files in the folder; load them in the same tab.
A request of a few milliseconds is lost in Node's own start: record many of
those the first way. `kissly failures --calls` lists the references, and how
long each took.

- A small function's time may be shown under the function that calls it:
  Node joins the two when it makes them fast.
- Not on a site: it opens a debugger to every user of that machine.
