# The CLI compiles each project's server

**Status:** design, 2026-12-04. Nothing here is implemented.
**Supersedes:** Phase 3 and Phase 4 of `runtime-topology.md`, which are
folded into the steps below.

## Conclusion

Every project should get its own server binary, compiled from that
project's handlers. `tiger-web build` scans the handlers, writes a
generated Zig file, and runs the pinned Zig compiler on the framework
source plus that file. Today the CLI ships one prebuilt server with the
ecommerce demo's tables compiled in, and that server is wrong for every
other project: it files their writes under the wrong operation, drops
the write-ahead log entry, maps their status names to `storage_error`,
and creates the demo's tables in their database.

This is the direction the project already took and then lost. It is
also the only option under which a mistake in a handler is a build
error and never a runtime error.

## What it costs

Measured on this machine (i7-14700K, 28 threads, load 3 to 6, no
fuzzers running). Pinning the build to 4 cores gave the same times, so
core count is not what limits it.

| | Debug | ReleaseSafe |
|---|---|---|
| First build on a machine, empty caches | 11.7 s | 47.1 s |
| First build of a second project | 9.7 s | not measured |
| Rebuild after the generated file changes | 2.7 s | 16.1 s |
| Rebuild when nothing changed | 0.02 s | 0.02 s |

About 9 s of the first Debug build is the SQLite C file, compiled once
per project and then cached.

The user's machine needs the pinned Zig compiler: a 49 MB download,
340 MB unpacked, once per machine. Each project keeps about 70 MB of
build cache. The machine that runs the built server needs neither.

Rebuild time grows slowly with project size (measured with synthetic
operations added to the ecommerce app):

| Operations | Debug rebuild | ReleaseSafe rebuild |
|---|---|---|
| 30 (today's ecommerce app) | 2.7 s | 16.1 s |
| 130, extra ones TypeScript | 3.1 s | 17.0 s |
| 250, extra ones TypeScript | 3.5 s | 18.3 s |
| 130, extra ones native Zig | 3.6 s | 20.6 s |
| 250, extra ones native Zig | 4.8 s | 25.9 s |

That is about 4 ms per TypeScript operation and 10 ms per native one in
Debug; 10 ms and 45 ms in ReleaseSafe. A TypeScript-only project does
not compile the 24 ecommerce handlers, so its rebuild should be at or
under the 2.7 s baseline. That last figure is an estimate; the rest are
measured.

The larger cost is the work to get there. It is not "add a compile
step". The server is not yet generic: six separate things in it are
still the ecommerce demo. Section 1 lists them.

## What this changes about earlier statements

- **"The per-project compile was lost in April."** True, with a
  correction to how. The shell script `tiger-web` and the container
  script `focus-internal` both scanned a project's handlers into the
  framework checkout and ran `zig build` (`git show 1856a77^:tiger-web`,
  `git show 5ba5f5b:focus-internal`). Both were deleted on 2026-04-20,
  and commit `ff70def` ("Embed server + schema in focus binary") put a
  prebuilt server inside the CLI the same day. What existed was a
  compile inside a framework checkout, never a compiler delivered to a
  user's machine.
- **"It restores the fast path for scaffolded projects."** It does not
  restore it; they never had it. The April compile gave a TypeScript
  project an empty route table on purpose (`focus-internal`: "TS-only
  projects get an empty route table"), so every request took two round
  trips to the sidecar. The one-round-trip path for TypeScript handlers
  has only ever run inside the simulation build. The compile step makes
  it possible for real projects for the first time, and needs the
  scanner changes in step 3 to do so.

---

## 1. What is compiled into the server today

References are to commit `b1e1451`. Another change set is in progress
in `src/annotation_scanner.zig` and `src/protocol.zig`, so line numbers
there will move.

### The six things that are still the ecommerce demo

1. **The operation list.** `src/generated/operations.generated.zig`
   holds the demo's 30 operations. A scaffolded project numbers its own
   operations from 1, and the prebuilt server reads those numbers with
   the demo's list. Verified by running it: a `create_item` POST wrote
   its row and left the write-ahead log at 64 bytes.
2. **Which operations are writes.** The scanner writes `is_mutation` as
   a fixed list of demo names (`src/annotation_scanner.zig:1998-2008`).
   The file it emits for any other project does not compile. Verified:
   compiling the scaffolded project's `focus/operations.generated.zig`
   fails with "no field named 'page_load_dashboard'".
3. **The status list.** `Status` is written by hand in
   `src/message.zig:11`. A status name a project invents is turned into
   `storage_error` (`src/framework/server.zig:2249`).
4. **The scanner itself.** It is compiled against the demo's operation
   list (`src/annotation_scanner.zig:54`, `:408`). It rejects a
   body-less `[handle]` for any name not in that list (`:825`), and its
   query-table emitter loops over the demo's operations (`:2648`).
   Verified: scanning the two-handler scaffold produced a 30-entry
   table of demo operations and dropped the project's third handler.
5. **The database schema.** Opening a database runs the demo's embedded
   `schema.sql` (`src/storage.zig:319`, `:1059-1061`). Verified: the
   scaffolded project's database contains `products`, `orders`,
   `collections`, `users` and four more demo tables beside its own
   `items`.
6. **The request body limit and message layout.** `body_max` is the
   size of the demo's order request (`src/message.zig:503`), and
   `Message`, `EventType` and the root log entry are built from demo
   types (`:57`, `:524`, `:886`). A sidecar request body larger than
   that limit is not copied (`src/framework/server.zig:865`). Its effect
   on the handler was read, not run.

### Framework code that only lives outside `src/framework/`

`CLAUDE.md` says the framework imports nothing from the app except
through `App`. That is not the case: `src/framework/server.zig` imports
`message.zig`, `protocol.zig`, `sidecar_dispatch.zig` and three
generated files directly, 29 times (first at `:129`; the route table at
`:1012`, the query table at `:727`).

| File | Really is |
|---|---|
| `src/protocol.zig`, `src/sidecar_dispatch.zig`, `src/supervisor.zig`, `src/trace*.zig`, `src/main.zig`, `src/html.zig` | Framework |
| `src/state_machine.zig` | Framework, plus one fuzz helper tied to the handler table (`:35`) |
| `src/storage.zig` | Framework, plus the demo schema (item 5) |
| `src/app.zig` | Framework glue; domain only through what it imports |
| `src/message.zig` | Mixed: `Message`, `Status`, `PipelineResponse` are framework shapes filled with demo types |
| `src/sql.zig`, `src/handlers/*.zig`, `src/storage/schema.sql` | The ecommerce demo |
| `src/generated/operations.generated.zig`, `routes.generated.zig`, `prefetch.generated.zig`, `manifest.json`, `operations.json` | Scanner output for the demo |
| `src/generated/handlers.generated.zig` | Maintained by hand despite its name (its own note at `:13`) |

`src/framework/app.zig` holds an `AppType(config)` generic binding from
an earlier attempt. Nothing uses it except the unit-test file list
(`src/tiger_unit_tests.zig:50`).

### What a TypeScript-only project needs compiled in

- Its operation list with stable numbers, and which of them are writes.
- Its status list.
- Its routes, so the server can match a URL itself.
- The SQL of each `[prefetch]`, so the server can run it before the one
  round trip to the sidecar.
- Which operations are workers (a `[worker]` phase).
- Handler timeouts, once they exist. `decision-handler-timeout-contract.md`
  describes them; the scanner has no code for them yet.

### What `focus build` writes today, and why it is not enough

`cmd_build` (`cli.zig:177-216`) writes `manifest.json`,
`operations.json`, `operations.generated.zig` and `routes.generated.zig`
into the project's `focus/` directory, then runs the TypeScript
generator. Nothing compiles the two Zig files. If something did:

- `operations.generated.zig` would fail (item 2).
- `routes.generated.zig` is empty for TypeScript handlers: the emitter
  skips every file that is not `.zig` (`src/annotation_scanner.zig:2165`),
  because each route carries a Zig module (`handler: type`,
  `src/generated/routes.generated.zig:15`).
- No query table is requested (`cli.zig:205-211`), and the emitter
  could not produce a correct one (item 4).
- There is no status list.

Query extraction from TypeScript does work. Run against the TypeScript
example, the scanner extracted the SQL of 22 of its 23 `[prefetch]`
functions and marked the one dynamic query as needing two round trips.
It also extracted the scaffold's `list_items` query.

### Two more limits found while measuring

- A project with more than about 120 routes does not compile: the route
  table's own check exceeds Zig's default compile-time loop budget
  (`src/generated/routes.generated.zig:53`). Verified with 124 routes.
- The checked-in `prefetch.generated.zig` has 25 entries for 30
  operations (`:30`). CI regenerates and checks only the route table
  and the manifest (`build.zig:1167-1186`), so the other generated
  files go stale unnoticed.

---

## 2. The generic binding

### One generated file per project

The scanner writes one file, `tigerweb/project.generated.zig`, holding
everything in the list above: `Operation` (with `is_mutation` derived
from the handlers and `from_string`), `Status`, `routes`,
`prefetch_specs`, `workers`, and a `handler_imports` table naming the
project's native Zig handlers. It replaces the four generated Zig files.

The framework reaches it as a module named `project`. The build wires
it in; the framework never names a path inside a project.

### `App` is the same type for every project

The three cases differ only in data:

| Project | `handler_imports` | Routes | Dispatch |
|---|---|---|---|
| No native handlers | empty | all operations | every operation goes to the sidecar; one round trip where the query table has an entry, two where it does not |
| Native only (ecommerce) | all 24 | all operations | as today |
| Mixed | some | all operations | per operation, as `try_dispatch` already forks (`src/framework/server.zig:673-685`) |

The dispatch code in `src/generated/handlers.generated.zig` already
handles all three: an operation with no entry in `handler_imports` is a
sidecar operation (`:46`), and its slot in the cache union is `void`
(`:117`). Only the import table (`:83-108`) is per project.

So:

- The body of that file moves to `src/framework/handler_dispatch.zig`,
  parameterised on the import table. The scanner emits the table only.
- The scanner's `emit_handlers_zig` (`src/annotation_scanner.zig:2306`)
  is deleted. The divergence note above it closes by removal, not by
  teaching the emitter a second shape.
- A route becomes `{operation, method, pattern, query_params}` for
  every language. The server's matcher already uses only those fields
  (`src/framework/server.zig:1022-1038`). The native `route` function is
  found through `handler_imports`.
- `Message` becomes a framework type taking the operation list and a
  body limit. Each native handler already declares its own body type
  (`Context.BodyType`), so the `EventType` table in `message.zig` is
  derivable and the demo's types leave the framework.
- The schema leaves `SqliteStorage`. The CLI already applies a
  project's `schema.sql` (`cli.zig:760`).
- `server.zig` takes every domain type through `App`. A tidy rule then
  enforces what `CLAUDE.md` already claims.

### The build flags

- **`skip_native_routes`** is deleted, with `App.populate_native_routes`
  and both branches that read it (`src/framework/server.zig:687`,
  `:1018`). Its whole meaning was "this binary's route table belongs to
  some other app". A project's binary always has its own table.
- **`sim_force_sidecar_dispatch`** is deleted by giving the sidecar
  simulation its own project: the TypeScript example's handlers, which
  have no native side, so the ordinary per-operation fork sends
  everything to the sidecar. `build.zig:139-146` already names this as
  the flag's end condition.
- **`sidecar_count`, `pipeline_slots`, `config_verify`** stay. They are
  sizes, not mode switches.

### Where the ecommerce app lives

It stays the reference for simulation, fuzzing and benchmarks, and it
is built through the same project path as a user's project, so every
gate exercises that path. Whether its files move out of `src/` is an
owner question (section 8).

### TigerBeetle precedent, and where it stops

- **Pinned compiler.** `tigerbeetle/build.zig:44-61` refuses any Zig
  but 0.14.1 at compile time. This repo copied it (`build.zig:8-24`).
  The download script with a checksum per platform is also a copy
  (`zig/download.sh:5-13`, `:82-83`).
- **Options as a module.** `tigerbeetle/build.zig:388-414` builds one
  options module and hands it to every artifact. `build_options_for`
  (`build.zig:132`) follows it. The `project` module is the same move.
- **One composition root.** `tigerbeetle/src/tigerbeetle/main.zig:27-31`
  binds `StateMachine`, then `Replica`, once.
- **A second state machine chosen at build time.**
  `tigerbeetle/build.zig:131-135` and `tigerbeetle/src/vopr.zig:23-29`
  pick the accounting or the testing state machine by build option.
  This is the closest TigerBeetle comes to a swappable domain.

Precedent stops there. TigerBeetle has no user code: both state
machines are in its own tree, its users never run its compiler, and its
operation numbers are fixed by its own source. Delivering a compiler,
compiling source the framework did not write, and keeping an operation
list stable across a user's edits have no TigerBeetle answer. Those
parts are ours and are marked as such below.

---

## 3. Getting the compiler and the framework source to the user

**Compiler.** The CLI carries the table already in `zig/download.sh`
(version, mirror, one SHA-256 per platform). On first build it
downloads the archive, checks the hash before unpacking, unpacks into a
temporary directory, and renames it into place, so a half-finished
download is never used.

- Location: the user's cache directory, under `tigerweb/zig-0.14.1/`.
  Zig's own global cache goes beside it so nothing is shared with a Zig
  the user installed themselves.
- Offline: after the first download nothing needs the network. A first
  build with no network fails with one message naming the override.
- Override: an environment variable pointing at an existing Zig. The
  version check in the build file rejects a wrong one.
- Platforms: Linux and macOS on x86_64 and aarch64, the same four the
  native addon is built for (`build.zig:47-52`). The table already has
  the two Windows entries; Windows stays with its draft plan.
- Recommended: do the download, hash and unpack inside the CLI with the
  Zig standard library, so a user's machine needs no `curl`, `tar` or
  `xz`. Unpacking speed that way is not measured.

**Framework source.** Embedded in the CLI, the way the TypeScript
package already is (`cli.zig:532-565`), and written to the cache under
the CLI's own version. The source is 2.3 MB of Zig and 9.9 MB of
SQLite; compressed, 0.4 MB and 1.7 MB. The CLI binary is 19 MB today.
Embedding means the source always matches the CLI that scanned the
project, and there is no second thing to download.

**Shipping.** `tiger-web build --release` leaves one server binary in
the project. Deploying is copying that file. The `Dockerfile` copies a
project's binary where it copies a prebuilt `focus` today.

---

## 4. Measurements

Method: `git archive HEAD src` into the session scratchpad, a minimal
build file that builds only the server executable (the same inputs as
`build_tiger_web`, `build.zig:577-604`), and separate cache, global
cache and output directories. Nothing was written into the repository.
No server or build process was left running afterwards.

The tables are in "What it costs" above. Notes:

- "First build on a machine" includes compiling Zig's build runner and
  runtime support. "Second project" reuses those and recompiles SQLite
  (9.7 s Debug).
- Synthetic TypeScript operations were an enum member, a route and a
  one-query table entry each. Synthetic native operations were also a
  copy of `get_product.zig` each.
- One number is machine-specific in a way worth knowing: SQLite is one
  C file and Zig analyses a module on one thread, so a slower single
  core lengthens every figure and more cores shorten none.
- Not measured: ReleaseSafe for a second project, a real
  TypeScript-only server (it cannot be built until step 5), macOS.
- Possible later saving, not proposed now: shipping SQLite precompiled
  per platform would take about 9 s off a project's first build.

---

## 5. The dev loop

Today `dev` runs the server on a thread inside the CLI
(`cli.zig:737-743`) and restarts the sidecar on any source change
(`dev_watch_loop`, `cli.zig:382`). With a compiled server, the server
becomes a child process, and each change is sorted by what it touched:

| Change | What happens | Cost |
|---|---|---|
| Handler body only | Rescan; generated file is byte-identical; restart the sidecar only | as today |
| New or changed operation, status, route, or prefetch SQL | Rescan; generated file differs; compile; restart server and sidecar | 2.7 s measured, plus restart |
| `schema.sql` | Today prints "restart to apply" (`cli.zig:435`). Unchanged by this plan |  |
| Scan or compile error | Print it; keep the old server running |  |

"Byte-identical" is the whole test: the scanner is deterministic, so
there is no second notion of "did the annotations change".

Across a server restart:

- **The database** is a file and survives.
- **The write-ahead log** is reopened and recovered, including workers
  that were dispatched and not finished. This is safe only because the
  new binary's operation numbers agree with the old one's, which is
  what section 6 guarantees.
- **Shared memory** is named after the server's process id
  (`cli.zig:310-318`), so the new server makes a new region and the
  sidecar, restarted anyway, attaches to it. The old region is removed
  by the CLI.
- **Logged-in sessions** survive if `SECRET_KEY` is set
  (`src/main.zig:466`); they are signed cookies, not server state.
- **Requests in flight** are lost. In development that is acceptable.
  The port is unavailable for the moment between the two servers.

---

## 6. The operation list is a saved format

The number of an operation is written into every log entry
(`src/framework/wal.zig:102`) and read back as an operation on recovery
(`src/framework/server.zig:3166`). If numbers move, an old log is
replayed against the wrong handlers. So `tigerweb/operations.json` is
checked in, only ever grows, and is never renumbered.

What the scanner does today (`generate_operations`,
`src/annotation_scanner.zig:1888`): keeps existing numbers and gives a
new name the next free one. That part is right. What is missing:

- A registry file that cannot be read is treated as empty, and
  everything is renumbered from 1 without a word (`:1918`). It must be
  an error. Only a file that does not exist means "new project".
- No check that numbers are unique or that `root` is 0.
- The 256th operation overflows a `u8` (`:1965`) instead of reporting
  that the list is full.
- The template's `.gitignore` ignores `*.wal` and `*.db` and says
  nothing about the registry, so it is checked in only by luck. The
  generated Zig and TypeScript files should be ignored and the registry
  named as kept.

Rules:

- An operation whose handlers are deleted stays in the registry and in
  the enum forever. It has no route and no handler, so it can never be
  dispatched. Its number is never reused.
- A rename is a new operation with a new number.
- `tiger-web build --check` fails if a build would change the registry.
  CI runs it, so a registry change is always a reviewed diff.

**Existing logs.** The ecommerce registry does not change, so logs made
by this repository's own binaries stay valid. Scaffolded projects' logs
contain only the root entry (the bug in section 1), so there is nothing
to migrate. `decision-worker-api.md` item 8 records that the log has no
users yet.

**What the registry file cannot prove** is that the log on disk was
written under an earlier version of the same list. The root entry
identifies nothing (`src/framework/wal.zig:132-150`). Storing the
operation count and a checksum of the list as it was when the log was
created would let a new binary check that its list still starts the
same way. That changes the log format, which is under review
separately, so it is an open item (section 8), not a step.

---

## 7. Steps

Each step is one commit with every gate green, test first. Nothing
ships that a later step is known to replace.

- [x] **1. The failing test.** `zig build test-project`
  (`src/project_tests.zig`): scaffold a project, add a handler with a
  status of its own, run it under `focus dev` with the real sidecar,
  create and archive an item, and assert the log holds one entry for
  each under the number the project's registry gave it. It fails today
  at the first request: the server refuses to pair with the project's
  sidecar (registry checksum mismatch) and answers 503. It is not yet
  part of `ci`; step 6 adds it. The existing smoke test
  (`src/scripts/ci.zig:96-125`) only checks that files exist, which is
  how this went unnoticed.
  - The "one sidecar round trip" assertion is added in step 3, with the
    counter that step needs anyway; nothing observable distinguishes
    the two paths from outside the process today.
  - Found while writing it: `focus dev` leaves `/tmp/focus-dev-<pid>.sock`
    and `/dev/shm/tiger-<pid>*` behind on a clean SIGTERM. Fix in step 6
    and assert it here.
- [x] **2. Scanner stops knowing the demo.** Valid operations come from
  the scan and the registry; the scanner no longer imports the demo's
  `Operation`. Registry hardening from section 6: an unreadable or
  inconsistent registry is an error, new operations are numbered in
  name order, the 256th is an error, `focus build --check` fails when
  the registry would change, and the scaffold's `.gitignore` keeps the
  registry and ignores the generated files.
  - `is_mutation` is derived: an operation is a read only when its
    `[handle]` body names neither `db` nor `worker` (a Zig `_ = db;`
    discard does not count). No handler in the scan, or a `[worker]`
    phase, means write. The server refuses writes or dispatches
    returned for a read operation, so a wrong "read" cannot apply
    writes outside a transaction and the log.
  - The derived answer does **not** equal the old hand-written list,
    as this plan first assumed. `request_login_code` and
    `verify_login_code` were listed as writes, but their Zig handlers
    are stubs that write nothing; they are now reads in the reference
    app. `src/message.zig` pins the derived list by hand.
  - Until step 5 the TypeScript example still runs against the
    reference app's operation list. Its login handlers do write, so
    under `focus dev` those two requests are now refused. They work
    again when the example is compiled as its own project.
  - The scanner still imports the demo's `Status` (step 3).
- [x] **3. Scanner emits the whole project file.** Status list, routes
  for every language, query table sized by the registry, worker list,
  native import table, an explicit compile-time budget for the route
  check. Dispatch body moves to `src/framework/handler_dispatch.zig`;
  `emit_handlers_zig` and both divergence notes are deleted. CI's
  freshness check covers every generated file.
  - [x] **3a. Status list.** `Status` is generated: `ok` and
    `storage_error`, then every status a scanned `[handle]` returns.
    The hand-written list in `src/message.zig` is gone and the scanner
    imports nothing from the demo. The TypeScript pattern only matched
    `status: "x"`; handlers return a bare string (`return "failed"`),
    so no TypeScript status had ever been extracted and the
    render-covers-every-status check never ran for them. With the
    pattern added it found three renders in the example that did not
    name `ok`; fixed. The reference app's list lost `invalid_code` and
    `code_expired`: nothing in `src/handlers/` returns them (the login
    stubs again).
  - [x] **3b-1. A route is data for every language.** The table no
    longer carries a Zig module; TypeScript handlers get entries; the
    app finds a native handler through the dispatch table. The route
    check has an explicit compile-time budget. No behaviour change: no
    binary yet compiles a TypeScript project's table.
  - [x] **3b-2. One round trip must not skip the route function, and
    must stay one round trip.** Blocks any binary from using a
    TypeScript project's table.
    - **The defect.** The 1-RT plan (2026-04-07) said the framework
      routes "via `app.zig:handler_route()`", the native route
      function. What was built matches the URL pattern only, then
      sends the path `:id` and the raw body. The handler's `route`
      never ran on that path. No record that this was a chosen
      trade-off in the owner's prompts, the decision doc or the commit
      messages. Worker completions are not affected: they have no
      route (owner, 2026-04-09). Throughput was the point of this path
      (owner, 2026-12-04), so the fix keeps one round trip.
    - [x] **(i) The sidecar runs `route` inside the one round trip.**
      The combined call carries the request's method and path
      (protocol version 3). The sidecar runs the named operation's
      `route` before `handle`, through the same code as the
      two-round-trip path (`packages/ts/src/route_request.ts`), so
      `handle` gets the same `ctx` either way.
      - The handler declines: the sidecar tries the other routes in
        the table in the same call. Two operations can share a pattern
        (`GET /products` is list or search); the server only guessed
        the first. If another accepts, the answer is `rerouted` with
        that operation's queries and the server carries on as on the
        two-round-trip path. Plain list stays one trip, search takes
        two. Before, the fast path served every search as a list.
      - Nothing accepts: `route_declined`, and the client gets the
        unmapped response. On the two-round-trip path this used to be
        a 503.
      - A route body over `body_max` is refused (503 and a warning);
        it used to reach `handle` as an empty body.
      - **Measured** (2026-12-04, ReleaseSafe, real TypeScript sidecar,
        every request forced through it, 4 connections, 100k requests,
        3 runs each, req/s):

        | mix | before | after |
        |---|---|---|
        | list_products | 31.9k–32.7k | 31.2k–33.9k |
        | create_product | 24.4k–25.7k | 25.9k–26.5k |
        | create 80 / list 20 | 21.7k–22.8k | 22.3k–23.1k |

        No loss. Four connections because above the slot count the
        numbers measure the pacing defect below, not this change.
    - **(ii) The server's own queries must be given what `route`
      returns.** Still wrong after (i), reproduced with the real
      sidecar: a second `create_product` with the same id was looked
      up with the path id (zero), found nothing, and the INSERT failed
      ("handle SQL failed", empty 200) where the two-round-trip path
      answers `version_conflict`. `transfer_inventory` looks up
      `msg.body.target_id` in the raw body.
      - [x] **(ii-a) The sidecar refuses rows fetched for the wrong
        parameters.** The server cannot know what `route` will return,
        so what it runs before `route` is a prediction. It now sends
        the parameters it gave each query with the call (protocol
        version 4). The sidecar works out from the manifest's new
        `queries` list what `route`'s result calls for and compares,
        byte for byte. If they differ it answers `rerouted` with the
        same operation, and the server runs the queries as the
        handler's `prefetch` declares them: two round trips, right
        answer, one warning per operation. So a prediction the scanner
        gets wrong costs time and never a wrong row; that includes a
        body field the server could not find, and text where the
        handler would pass a number. The duplicate create now answers
        "Product already exists". Measured, 64 connections, req/s:
        `get_product` 68k and a create whose id is predicted 72k (one
        trip); a create whose id is in the body 44k (two trips).
      - [x] **(ii-b) Predict more, so those stay one trip.** The
        scanner now reads what `route` returns the way it already reads
        `prefetch`: where `id` and each `body` field come from (a path
        parameter, a field of the request's JSON body with the
        fallback `route` gives it, the zero id). The server predicts
        from that: `create_product` and `create_collection` take the
        id from the body, `transfer_inventory` the target from the
        path's second parameter, `verify_login_code` the email from
        the body. A shape the scanner does not follow (two object
        returns, a spread, `Number(...)`, a query parameter, a name
        bound twice) is not guessed at: the operation takes two trips
        and the build says so. A predicted value too long to send
        falls back to two trips for that request. Measured,
        64 connections, req/s: a create whose id is in the body
        44k → 72k; `verify_login_code` 70k; `transfer_inventory`
        (two writes) 41k. No refusals by the sidecar in any run.
        Not done here: `create_order` stays two trips (its SQL is
        built at run time), and a query-string parameter is not
        predicted.
    - **Found while measuring. All of it predates this step.**
      - [x] **A tick is 10 ms again, and the loop no longer waits out
        the tick with a request in flight.** The main loop ticked on
        every pass while a pipeline slot was busy, and the sidecar
        response timeout (500 ticks, meant as 5 s), the overload check
        and the worker deadline are counted in ticks: they ran out
        within a millisecond of polling. Seen: a 17 ms answer cut off
        with "response timeout (500 ticks)" and a 503. And a request
        that arrived during the 10 ms wait was sent to the sidecar and
        its answer not looked at until the wait ended (99 req/s on one
        connection, since April). Now `tick` is time, `poll` takes the
        sidecar's answers between ticks, and the idle wait ends at the
        first completion (`run_once_for_ns`, our one addition to
        TigerBeetle's IO; its tests are ported with ours added).
        `list_products` through the real sidecar, req/s before → after:
        1 connection 99 → 18k, 4 connections 8k–12k → 41k,
        16 connections 17k–19k → 50k, 64 connections 7k → 52k. Idle
        CPU is unchanged at zero.
      - [x] **A sidecar serves every pipeline slot at once.** Since
        57c5b82 a sidecar was given one request at a time
        (`acquire_ready_channel`; found by bisect: 35k → 6k req/s at
        64 connections that day), so the slots never ran together and
        one slow handler held up every request. A channel is no longer
        exclusive; the slot count is the bound. With the pacing fix
        under it: 4 connections 41k → 48k, 64 connections 52k →
        54k–63k. The gain is small here because `list_products`
        answers in microseconds; the point is the slow handler.
      - **At 128 connections a few requests time out, and that is the
        connection limit, not a defect.** `connections_max` is 128. The
        load generator dials a few connections more than it was asked
        for; with all 128 held open by keep-alive those wait in the
        listen queue (8 left there after the run, 8 timeouts) and are
        never accepted. 127 connections: no timeouts, 41k–52k req/s.
        What a client beyond the limit should see (wait, or be
        refused) is an open question for the owner, below.
      - [x] **Two requests in flight lost each other's writes.**
        2,000 concurrent `transfer_inventory` requests of 1 were all
        answered "Transferred"; the target gained 500 (four slots).
        Each request's rows are read before the sidecar is called and
        its writes are computed from them, so a second request that
        read before the first one wrote overwrote it. Reachable with
        one sidecar since "A sidecar serves every pipeline slot at
        once" above; with several sidecars before that. Now one
        mutation at a time is between its rows and its writes; reads
        still use every slot (`docs/internal/decision-mutation-turn.md`).
        142,000 transfers over the measuring runs, all applied.
        64 connections, req/s: transfers 41k → 30k, a create 72k →
        52k, reads unchanged (58k–70k). The numbers before were for
        wrong answers.
      - A new connection is accepted on the next tick, so a client
        that does not keep its connection open waits 5 ms on average
        (100 req/s on one such connection). Same before and after the
        pacing change. A request the handler's `route` declines closes
        the connection, so it shows there too.
      - [ ] A worker dispatch whose frame is too large stays pending
        for ever and logs a warning on every poll
        (`dispatch_pending_workers`). Goes with `worker-sdk.md`.
      - [ ] `zig build fuzz -- smoke` failed twice in about 150 runs
        with the output lost; the gate script now keeps every log.
      - The server panics on a `--sidecar` socket path longer than a
        `sockaddr_un` (unreachable in `posix.bind`).
      - The protocol guide gives `request_id` as u32 for every frame;
        CALL and RESULT on the request path are u64.
      - [x] The scanner wrote a route's query parameter list in a
        form `zig fmt` rewrites, so the committed routes file could
        pass the format check or the freshness check, not both.
      - The two-round-trip path captures a handler's queries by
        calling its `prefetch` with a recording database. An `async`
        prefetch is not captured in full: the call returns at the
        first `await` (read from the code, not yet reproduced; the
        example's `create_order` was rewritten around it). One-trip
        operations are not affected (the
        scanner extracts their queries). Needs its own fix before a
        project that always takes two trips can be trusted.
      - The example's generated files are regenerated and committed
        (they had gone stale); CI does not check their freshness yet
        (3e).
  - [x] **3c. Query table sized by the registry, worker list.** The
    query table has had one entry per registry value since step 2
    (unused values and two-trip operations are null). The worker list
    is `Operation.is_worker`, generated beside `is_mutation`: an
    operation is a worker when the scan holds a `[worker]` phase for
    it. The scanner now refuses a `[route]` or `[prefetch]` on a
    worker, and the server refuses at compile time a route table that
    names one.
    - In the reference app's list every answer is still `false`: its
      three worker operations have handlers only in the TypeScript
      example, which is not scanned for that list. True from step 5.
    - Not yet checked at run time: a route result or a dispatch that
      names the wrong kind of operation. The first needs the sidecar
      simulation to have real workers (step 7); the second is step 2
      of `worker-sdk.md`.
  - [x] **3d. Dispatch body to `handler_dispatch.zig`; delete
    `emit_handlers_zig`.** `src/framework/handler_dispatch.zig` is the
    old hand-kept file's body, as a function of the project's types
    and its table of native handlers. `handlers.generated.zig` is now
    really generated and holds only that table (24 imports for the
    reference app; empty for a TypeScript project). The old emitter
    and both divergence notes are gone. `src/handlers.zig` binds the
    two for the reference app; the server reaches it through `App`
    (two fewer direct imports).
    - The scanner cannot be built when a generated file is missing or
      broken, because it imports `protocol.zig`, which reaches the
      generated files. Met here: the table had to be written by hand
      once (and matched the generator's output). Ends with step 6,
      when the CLI carries a built scanner.
    - `adapters/zig_adapter.zig` also says it generates this file. It
      belongs to the unused `src/framework/app.zig` binding and goes
      with it in step 4.
    - The dispatch still requires every native handler to export
      `gen_fuzz_message`. Right for the reference app; to be decided
      for a user's native handlers when step 5 lets one exist.
  - [x] **3e. One project file; CI freshness for all of it.** The
    scanner writes `project.generated.zig` (one flag,
    `--project-zig=`): operations, statuses, registry checksum,
    routes, the server's queries, the native handler table. It
    imports only `std` and the project's own native handlers; its
    tables are functions that take the framework's types
    (`src/framework/project.zig`), so the text is the same wherever
    the project lives. `src/project.zig` binds it for the reference
    app, and a test compiles a TypeScript project's file against the
    same framework types. The four old files and their flags are
    gone.
    - CI regenerates and compares: the reference app's file, the
      sidecar simulation's file, the manifest and the registry (in
      `build.zig`), and the example's `focus/` after its own build
      (in `ci.zig`).
    - `sim_sidecar_project.generated.zig` is the example's scan, kept
      so the sidecar simulation can use its query table under
      `sim_force_sidecar_dispatch`. Both end with step 7.
    - The scanner still cannot be built when the project file is
      missing (see 3d). Ends with step 6.
- [x] **4. The framework takes the domain through `App` only.**
  - `protocol.zig` and `sidecar_dispatch.zig` are framework files now
    (`src/framework/`). The protocol's write and query limits were the
    shop's order size; they are the framework's own numbers (same
    values), and the shop asserts its requests fit (`src/project.zig`).
  - `server.zig` imports nothing of the app. `zig build tidy` refuses
    an import that leaves `src/framework/`, with two named exceptions:
    the tracer (ends with step 5) and TB's `Timeout` in the module hub.
  - `Message` is `framework/message.zig`'s `MessageType(Operation,
    body_max, handler_imports)`. The `EventType` table is gone: each
    native handler names its body type, and `Message.BodyType(op)`
    reads it from the handler table.
  - The schema left storage: `SqliteStorageType(schema)`. The shop's
    schema and its one migration are data in `src/project.zig`; a
    project with none gets an empty database (tested).
  - `src/framework/app.zig` and `adapters/zig_adapter.zig` are
    deleted. The one part worth keeping, the comptime check of a
    native handler's four phases, never matched the real handlers; it
    is corrected and now runs for every native handler, so a wrong
    signature fails the build naming the operation and the phase.
  - Found on the way:
    - [x] A list query run for a sidecar handler returned at most 18
      rows (the shop's page size), silently; the starter template asks
      for 50. Now every row the query yields, bounded by the buffer;
      rows that do not fit fail the query with a warning.
    - [x] A prefetch query that failed (bad SQL, rows that do not fit)
      reached the handler as "no rows" on both the one-trip and the
      two-trip path. A handler cannot tell it from an empty table. Now
      the request fails with a fixed 500 and the handler is not
      called. On the one-trip path the server's own run of the query
      failing only drops the request to two trips, where the handler's
      declaration decides. That is deliberate: the one-trip run uses
      predicted parameters before `route` has run, so its failure can
      be a wrong guess and decides nothing. This also ends
      the wrong row-set count when fewer than 6 bytes were left. A
      query that fails part-way through its rows used to return the
      rows so far; it is a failure now. A query list cut short used to
      send the handler fewer row sets; it fails the request too.
    - `Message` still carries five write-ahead-log fields (checksums,
      parent, op, timestamp) and `set_checksum`, which only its own
      tests use; the log has had its own entry header since it became
      a log of SQL writes. Moved as they were. To remove or to justify
      before step 10.
  - Left for step 5, where the binding for any project is written:
    - The body limit a project without native handlers gets. The shop
      keeps the size of its order request (672 bytes); a sidecar
      project's body is the request's bytes, so its limit should be the
      HTTP body limit (4096).
    - `src/storage.zig`, `src/state_machine.zig`, `src/supervisor.zig`,
      `src/html.zig`, `src/trace*.zig` are framework code still outside
      `src/framework/`. Storage's tests read the shop's tables, which
      is what keeps it there.
- [x] **5. The `project` module.** `build.zig` takes a project
  directory; the repository's default is the ecommerce app. All
  existing gates now run through the project path.

  Five compiler rules decide the layout. Each was run as a small
  experiment on 2026-12-04, not read from documentation:
  1. A module cannot import a file above its root file's directory.
     So the generated file cannot be a module root while it sits in
     `generated/` and imports `../handlers/x.zig`.
  2. A file cannot belong to two modules.
  3. Two modules may import each other, and may share a directory as
     long as no file is in both.
  4. Rule 2 is checked on every import a module's files mention, used
     or not. A file the framework's hub mentions can never be another
     module's root in the same binary.
  5. Only the root module's tests run, and in a test binary
     `@import("root")` is the test runner, not the test's root file.

  Tried first and dropped: the framework as a module (`tiger_web`,
  TigerBeetle's `vsr` shape) that every binary imports by name. Rules
  4 and 5 make it cost a second root file for every file that is both
  a binary's root and mentioned by the hub (`main.zig`, `replay.zig`,
  each benchmark), and a rebuild of how the thirty unit-test binaries
  run. One such root was written and reverted (`c275b6d`).

  What is built instead, checked in an executable and in both kinds
  of test binary:
  - A binary's root module holds the framework's files by path, as
    today. Nothing about roots or test binaries changes.
  - The project is a module, `project`. Its files reach the framework
    through one named import, `host`: the root file of the binary the
    project is compiled into, which declares
    `pub const tiger_web = @import("tiger_web.zig");`. The build gives
    `host` to the project module; it is the binary's own root module.
  - The framework reaches the project only as `@import("project")`.
    No file of either imports a file of the other by path (rule 2).
  - A project with no Zig code: the module's root is the generated
    file, which imports only `std`, so it needs no `host`.
  - A project with Zig code (the shop; later a user's mixed project):
    the root is a hand-written `project.zig` at the top of the
    project (rule 1), which re-exports the generated tables by name.
    The framework asks only for the generated names, so both kinds
    look the same to it.
  - The shop's own tests (in its handlers and types) need the shop's
    files in a root module (rule 5): one test binary where `project`
    and `host` are both the root module itself.
  - The shop stays in `src/` (rule 3); moving it is owner question 4.
  - No longer a problem: the scanner imports only the wire protocol
    and the HTTP parser, neither of which reaches a generated file
    since step 4, so a missing project file no longer stops the
    scanner from building.

  - [x] **5a. The shop becomes the `project` module.** In the server,
    both simulations, the fuzzers, the replay tool and the benchmarks
    the shop's files (`project.zig` as root, `handlers/`,
    `prelude.zig`, `message.zig`, `sql.zig`, `fuzz_messages.zig`, the
    schema) are a module of their own. They name the framework only as
    `@import("host").tiger_web`; everything else names the shop only
    as `@import("project")`. `app.zig` derives `Message`, `Storage`,
    the routes and dispatch from the project's generated names and
    knows no particular project. `build.zig`: `project_add`.
    - Unit tests: a file that reaches a project is tested once, in the
      aggregated binary (`tiger_unit_tests.zig`), where the project's
      files are in the root module so that their own tests run. Eight
      per-file test roots went. Counts: unit tests 1811 to 1393,
      simulation 265 to 255, sidecar simulation 279 to 269. All of the
      difference is repeats: the same test collected by several
      binaries. The aggregated binary runs 419 and its own check that
      it lists every file with tests now runs too (it had never been
      run, and was failing).
    - The scanner and the scripts binary get no project, so the
      scanner still builds when the project file is missing.
    - A failing `test-project` run leaves its shared-memory files in
      `/dev/shm` (seen twice, removed by hand). To fix with step 6,
      when that test turns green; check a killed server's cleanup then.
    - Found on the way: the changelog parser crashed on the
      repository's own `CHANGELOG.md` (fixed); a storage test wrote a
      fixed file in `/tmp` while storage tests run in several binaries
      at once (fixed).
    - Not done here: `state_machine_test.zig` and the other tests about
      the shop still sit on the framework's side and name the shop
      through `project`. They compile only with the shop as the
      project, which is all there is until 5c.
  - [x] **5b. The binding for a project with no Zig code.** Nothing
    more was needed in the framework: with the TypeScript example's
    project file as the project, the server compiled once the shop's
    load generator moved to the shop (`benchmark_load.zig`; `tiger-web
    benchmark` says so when a project has none). Body limit: the HTTP
    body limit. Storage: no schema. Handler table: empty.
    - Run for real on 2026-12-04, the example's server with its own
      sidecar, 64 connections: 19,968 transfers of 1 answered and
      19,968 applied; transfers 30k req/s, creates 53k, reads 60k
      (list) and 71k (one product). The same as the shop binary with
      every request forced through the sidecar, which is what was
      measured before.
    - CI compiles it: `zig build check -Dproject=...` in the fast
      layer.
  - [x] **5c. `build.zig` takes `-Dproject=`.** The root file of the
    project to compile in; default the shop. With another project the
    simulations, fuzzers, benchmarks, unit tests and replay tool are
    not built (they are written against the shop's types): what is
    built is that project's server.
  - Found on the way, each to be fixed test-first:
    - [x] **A handler's write that failed was answered 200.** The
      server logged a warning, applied the request's other writes,
      committed, and sent the page the handler rendered for success.
      Seen with a missing table: 19,968 transfers "succeeded" and
      nothing was written. A constraint violation took the same path.
      Now the request is rolled back whole (no write, no log entry, no
      worker dispatch) and answered with a fixed 500. A write list cut
      short, which used to drop the rest silently, fails the same way.
      A handle RESULT the server refuses (cut short, or writes from a
      read operation) was answered 200 with an empty page; it is a 503
      now, like every other refused frame. Still open, in the worker
      plan (step 3): a completion handler whose write fails is
      cancelled like any slot, the worker's result is dropped and the
      dispatch stays in flight until restart.
    - The example has no `schema.sql`; it has lived on the shop's
      tables being created by the server. It needs its own for step 6.
      It cannot be added before: `focus dev` applies a project's
      `schema.sql` and then starts a server that still holds the
      shop's schema, which treats that database as fresh (its
      `user_version` is 0) and creates the same tables again.
    - [x] `tiger-web schema apply <file> --db=<path>` (the order the
      help text gave) is refused; only `schema --db=<path> apply
      <file>` works: options come before positional arguments in
      every command. The help text now gives that order (step 8).
- [x] **6. The CLI drives the compiler.** Compiler download and cache,
  embedded framework source, `build` = scan + compile, `dev` runs the
  built server as a child. **Deleted:** the server thread inside the
  CLI (`run_server`), `focus_options`, `skip_native_routes`,
  `populate_native_routes` and its two branches, the CLI's own copy of
  the framework and SQLite. Step 1's test is green and part of
  `ci -- clients`.
  - **One build file for both builds.** `build_project.zig` builds a
    project's server and nothing else. The repository's `build.zig`
    imports it for the server, and the CLI runs it as the build file on
    a user's machine, so the server a user gets is put together by the
    code CI tests.
  - **The source the CLI carries is not a list.** `src/source_archive.zig`
    starts from the build file and the server's root and follows every
    import and embedded file (read from the token stream), plus the
    SQLite directory: 71 files, 2.9 MB compressed. A build-time
    dependency file makes the archive again when one of them changes.
    The proof that it is enough is `test-project`, which compiles a
    server from the unpacked archive.
  - **Where things go on a user's machine** (`src/toolchain.zig`):
    `<cache>/zig-0.14.1/`, `<cache>/source-<id>/`, and the compiler's
    caches, all under the user's cache directory (`TIGERWEB_CACHE`
    moves it; `TIGERWEB_ZIG` names a compiler already there). The
    build cache is per machine, not per project as section 3 said: a
    second project then does not compile SQLite again. Directories are
    unpacked beside their name and renamed, so one that exists is
    whole. The compiler's hash is checked before unpacking; a test
    holds the table to `zig/download.sh`.
  - **Measured** (empty cache, this machine): download, check and
    unpack the compiler, unpack the source, first optimized build:
    63 s in all. Unpacking the compiler with the standard library:
    4.2 s. First Debug build from the unpacked source: 11.3 s.
    `test-project` with warm caches: 2 s.
  - **`build` makes the server that ships, `dev` makes its own.**
    `focus build` compiles ReleaseSafe to `focus/bin/tiger-web`;
    `focus dev` compiles Debug to `focus/dev/bin/tiger-web` and runs
    that. Not `build --release` as question 5 proposed: a plain
    `build` that left a Debug server to be deployed by mistake is the
    wrong default, and `dev` must not replace the one that ships.
  - **The server says when it is ready, always.** It printed its port
    on stdout only when started on port 0. `dev` starts it on a fixed
    port too and still has to know when its shared memory exists, so
    the line is now unconditional (one path, not two). New flag
    `--log-quiet` (warnings and errors only) replaces the in-process
    `quiet` option.
  - **`dev` stops when the server stops on its own.** A server that
    exits has found something wrong; it is not restarted over.
  - The example has its own `schema.sql`, a copy of the shop's that CI
    compares.
  - Found on the way:
    - [x] **A sidecar restart could crash the server.** Found by the
      dev loop, which restarts the sidecar on every save. Three defects
      in how the two sides share a slot, all fixed on the server side:
      - A new sidecar process starts with "nothing seen" and ran the
        last request left in every slot again. A slot the server is
        done with now carries a zero checksum, which a sidecar skips.
      - A request cancelled because its sidecar died never gave its
        slot back, and the server asserted on a state byte the sidecar
        also writes. The server now keeps its own record of which
        slots it is waiting on, and gives the slot back whenever the
        request ends.
      - One answer nobody was waiting for made a slot unusable for
        good: "has the sidecar answered" compared two counters that
        only agree while every call is answered exactly once. The
        server now asks whether the sidecar's counter moved since the
        call was written, and skips an answer to a different request.
      The simulation missed all three because its sidecar kept its
      memory across a "disconnect". It can now start as a new process,
      and four tests hold the cases; the dev-reload test in
      `zig build test-project` holds the crash end to end (it fails
      with the old server). The worker region has the first defect
      too: recorded as defect L in `worker-sdk.md`.
    - [x] One save caused two rebuilds: changes arriving during the
      watcher's 200 ms pause were left queued.
    - The `Dockerfile` runs `focus start`, a command that never
      existed. How a TypeScript project is started in production is
      not written down anywhere: the server can supervise the sidecar
      (`start -- <command>`), but the sidecar has to be told the shared
      memory's name, which contains the server's process id. For
      step 10's guide page.
- [x] **7. Sidecar simulation gets its own project.** **Deleted**
  `sim_force_sidecar_dispatch` and
  `src/generated/sim_sidecar_project.generated.zig`.
  - `zig build test-sidecar` is compiled with the TypeScript example's
    project file, the one `focus build` writes and CI compares
    (`examples/ecommerce-ts/focus/project.generated.zig`). The server
    under test is the one a TypeScript user gets: no native handlers,
    so the ordinary per-operation fork sends everything to the
    sidecar, and no schema compiled in (the simulation applies the
    example's `schema.sql` to each in-memory database, through
    `Storage.script_execute`). A test pins this, so the example
    gaining a Zig handler cannot quietly take requests away from the
    sidecar under test.
  - Found on the way:
    - [x] Eleven uses of a made-up path in the two-trip tests. The
      switch sent any path to the sidecar; a real server answers a
      path its route table does not hold as unmapped, before any
      sidecar. So the tests covered a request no server serves, and
      with the switch gone some would have passed on the unmapped
      answer (also a 200). They now use the example's real two-trip
      route, `POST /orders`, and assert the handler's page.
    - [x] Sidecar dispatch matched the route table twice per request
      (once to learn the operation is the sidecar's, again for the
      one-trip prediction), and kept a fallback for "no route" that
      nothing could reach. The match is passed down.
    - [x] `src/app.zig`, which binds any project, held four tests of
      the shop (a products insert, the shop's handlers, the two
      cross-language vector files). Moved to `src/project.zig`.
      `src/storage.zig`'s tests took the shop's tables through the
      binding; they have their own table now.
    - [ ] **Two sidecars on one region both answer every CALL.** Seen
      in the simulation (four CALLs counted eight times) and true of
      the real sidecar by reading: each process polls every slot.
      Handlers return their writes and the server applies them once,
      so nothing is written twice, but two processes write the same
      answer bytes at once. A user's build has one sidecar
      (`sidecar_count_default`), so only `-Dsidecar-count` above one
      in the repository reaches it. To decide with the hot-standby
      work: slots owned per sidecar, or one region per sidecar.
- [x] **8. Names (Phase 3 of `runtime-topology.md`).** One distributed
  binary, `tiger-web`, with `new`, `build`, `dev` beside `start`,
  `trace`, `schema`, `benchmark`. `.focus` became `.tigerweb`,
  `focus/` became `tigerweb/`, `templates/ts/dot-focus` became
  `dot-tigerweb`; the example, `src/tidy.zig`, `src/scripts/ci.zig`,
  `CLAUDE.md`, and item 18 of `todo.md` followed. The name is gone
  from the code; what is left is history (`runtime-topology.md`, the
  changelog, the context of one decision record, earlier notes in
  this plan).
  - **How the one binary has the server's commands.** The CLI holds
    no server, so `start`, `trace`, `schema` and `benchmark` are
    passed on: the CLI replaces itself (`exec`) with the server the
    project built, `tigerweb/bin/tiger-web`, arguments unchanged.
    `tiger-web start ...` is then the same command line in a project
    directory and on the machine the server is copied to. Before a
    build it says which command to run first. Held by a test in
    `zig build test-project`.
  - **The `focus` build target is renamed, not deleted** (`zig build
    cli`). The first plan folded the CLI into `src/main.zig`. With a
    server per project that cannot be: the CLI carries the source
    servers are built from. So the repository builds two programs of
    one name: `zig-out/bin/tiger-web`, the reference app's server,
    which every test, benchmark and script here runs, and
    `zig-out/dist/tiger-web`, the CLI that is handed out.
  - Nothing migrates an existing project's `.focus` and `focus/`:
    there has been no release, so there is none outside this
    repository.
  - Found on the way: the server's help text gave the `schema`
    arguments in an order its parser refuses (see step 5's list);
    corrected. The `Dockerfile` now says it does not work yet, and
    points at step 10.
- [x] **9. Dev rebuilds on a changed project file** (section 5).
  Implemented with step 6 (`dev_reload` in `cli.zig`): after a rescan
  the project file is compared byte for byte; the same means restart
  the sidecar, different means compile and restart both, a failed scan
  or compile means restart nothing. Tried by hand (edit a handler body;
  add an operation and request it on the same port), and held by a
  test in `zig build test-project`: a scaffolded project under `dev`
  has a handler edited (sidecar restarted, same server) and an
  operation added (server rebuilt, same port).
- [ ] **10. Close out (Phase 4).** Simulation and integration tests
  aligned; `CLAUDE.md` architecture section; a guide page for `build`
  and `dev`; a decision record for this design in `docs/internal/`;
  delete `runtime-topology.md` and this plan.

Steps 2 to 4 are where the effort is. Steps 6 and 8 are where things
are deleted.

---

## 8. Open questions for the owner

1. **Requiring a compiler download on first use.** 49 MB once per
   machine, 12 s on a project's first build. The alternative is a
   prebuilt server that loads tables at startup, which gives up
   build-time errors. *Recommendation: accept it.*
2. **255 operations for the life of a project, deleted ones included.**
   The number is one byte in the log header, the message and the wire
   frames. The demo already uses 29. Widening it is a format change in
   three languages, and costs least before the first release.
   *Recommendation: widen to two bytes now, as its own commit.*
3. **Should a log remember which operation list wrote it?** (end of
   section 6.) *Recommendation: yes, decided together with the review
   of the log that is already under way, not before it.*
4. **Where the ecommerce app lives.** In `src/` as now, or moved to
   `examples/` once step 5 makes it an ordinary project.
   *Recommendation: leave it in `src/` through step 10 and move it
   afterwards as one mechanical commit. Moving it earlier mixes a
   24-file move into the commits that change behaviour.*
5. **Debug or ReleaseSafe for `dev`.** Debug rebuilds in 2.7 s and
   turns the expensive checks on; ReleaseSafe takes 16 s.
   *Recommendation: `dev` builds Debug, `build --release` builds
   ReleaseSafe.*
6. **What a client beyond the connection limit sees.** The server
   holds 128 connections. The 129th waits in the kernel's listen queue
   until one closes, with no answer and no log line. The alternative
   is to accept it, answer 503 and close. *Recommendation: keep the
   wait, which is what a bounded server does, and log once when the
   limit is first reached so that it is not silent.*
