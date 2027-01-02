# Changelog

Breaking-change tracking: see GitHub issues labeled `breaking-change`.

## Kissly (unreleased)

### Safety And Performance

- [#295](https://github.com/hireAlanAyala/kissly/pull/295)

  `kissly` has colours at a terminal, and only there: green passed, red failed, yellow look at it,
  cyan is there to be typed or opened. A mark stands before each result, long lines are broken by
  words, and one line that moves says what goes on and for how long. The text is the one a pipe is
  given. `NO_COLOR` takes the colours away. And `kissly new` says: keep it super simple.

- [#294](https://github.com/hireAlanAyala/kissly/pull/294)

  `kissly check` says how far it is, `working: playing the tests: 3 of 48, 20 s so far`, and its
  last line on standard error is what it came to: `check passed`, `check failed` or `check
  refused`. Its exit codes and its standard output are as they were.

- [#293](https://github.com/hireAlanAyala/kissly/pull/293)

  A command that takes long says so. A first `kissly build` was silent for minutes when its output
  went to a file, to CI or to an agent. Now every long step says what it does and how long it has
  been at it: `working: compiling the server, 40 s so far`, after ten seconds and then every
  thirty, and `done: compiled the server in 62 s`. The last line of a good build is `built ...`.

- [#292](https://github.com/hireAlanAyala/kissly/pull/292)

  Inside the build, and nothing you see changes: in our own repository the builds of a project
  can be kept, so that two of them can be compared afterwards. Off for everyone else. The
  application that keeps them takes a source file of up to 1 MiB.

- [#291](https://github.com/hireAlanAyala/kissly/pull/291)

  Inside the build, and nothing you see changes: `zig build test-compile -- --second=app` also
  changes each project a little and builds it again, many times in one folder, with what the
  application remembers of the builds before. Some builds are killed, and so is the application's
  server. A short form of it runs before each commit, and a long one each night.

- [#290](https://github.com/hireAlanAyala/kissly/pull/290)

  Two wrong words in `audit.txt` about how a query finds its rows are right now. The next `check`
  writes the lines again.

  - `SELECT max(id) FROM orders` was `reads all of orders`. SQLite reads one row for it, the last,
    and the line says so: `reads one row of orders`. A `max` or a `min` with a condition, a join or
    no index in its order still says `reads all of`.
  - A query that gives a count the name of a table, `(SELECT count(*) FROM lines ...) AS lines`,
    was `NOT KNOWN`. It says what it finds by.

- [#290](https://github.com/hireAlanAyala/kissly/pull/290)

  Inside the build, and nothing you see changes: the application that is to compile projects
  (`packages/compiler`) makes the project file and the manifest. `zig build test-compile --
  --second=app` builds every project of the repository with it and with the scanner, and compares
  every file. What it does not take yet is a list of names.

- [#290](https://github.com/hireAlanAyala/kissly/pull/290)

  The guide has a page for the moment it seems that Kissly cannot do something
  (`seems-impossible.md`): ten things people build, each said as what is remembered, what
  changes it and who sees it. `start.md` and a new project's `AGENTS.md` name it.

- [#289](https://github.com/hireAlanAyala/kissly/pull/289)

  `kissly trace` works again for a project in TypeScript or Rust. The server put a line only
  `kissly benchmark` reads into every trace, so the file was refused as damaged, by `kissly
  trace` and by a browser. Those lines also held a number of each visitor's, which a trace
  never should. It also traces the server `kissly dev` runs, in a project that was never built.

- [#289](https://github.com/hireAlanAyala/kissly/pull/289)

  Inside the build, and nothing you see changes: the compiler that is a Kissly application
  (`packages/compiler`) closes a build when every file is named and read, and the lists and the
  text of a project's generated files are made by functions both compilers use. Nothing uses it
  yet. It sends each request in one write.

- [#288](https://github.com/hireAlanAyala/kissly/pull/288)

  `kissly check` no longer says now and then, on a busy computer, that a worker sent nothing and
  ran out of time. The first `fetch` of a process connects and then waits a moment for Node to
  make its reader of HTTP ready. `check` took that for a worker that only waits, and moved its
  clock to the timeout.

- [#288](https://github.com/hireAlanAyala/kissly/pull/288)

  Two builds of the same TypeScript project leave the same bytes again. The list of the
  JavaScript a build made (`framework/run/compiled.json`) had its files in another order when
  some were taken from the build before.

- [#288](https://github.com/hireAlanAyala/kissly/pull/288)

  Inside the build, and nothing you see changes: the first part of a compiler that is a Kissly
  application itself (`packages/compiler`), which keeps what was read of each source file, and
  the code that sends it only files it has not read. Nothing uses them yet. `zig build
  test-compile` builds every project of the repository two ways and compares every file, then
  changes, builds and kills builds over and over in one folder.

- [#287](https://github.com/hireAlanAyala/kissly/pull/287)

  A save under `kissly dev` is on its page sooner in a large project: the process that runs the
  handlers starts on JavaScript the build made, where it compiled every TypeScript file at each
  start. `dev`, `start`, `check`, `repl` and `replay` all load it so.

  - The build now finds an error that only showed as the handlers loaded, such as a name
    declared twice, and says its line.
  - Handlers in `framework/` that are not whole, or not of their sources, are refused
    (`handlers_stale`) and not run.
  - A package that is TypeScript alone is refused by name: Node loads packages as they are.
  - `tsconfig.json`'s options, such as `experimentalDecorators`, now hold for the handlers that
    run. An `include` of `src/` had kept them from it.
  - Errors and stacks name your own file and line, as before.

- [#287](https://github.com/hireAlanAyala/kissly/pull/287)

  A save under `kissly dev`, and a `kissly build`, writes the generated files 0.2 s sooner: the
  generator is started as plain JavaScript, made once from the framework's own TypeScript, where
  a TypeScript loader was started at each save. What it writes is the same, and a project
  installs nothing more.

- [#287](https://github.com/hireAlanAyala/kissly/pull/287)

  Inside the build: what it knows of a project's actions is now kept as facts, one list for each
  source file, and the generated files are written from facts that were written out and read back.
  Nothing it generates changed. It is the first part of a build that reads again only the files
  you changed.

  - May change what you see: SQL of a Zig action that holds bytes that are not UTF-8 text, by an
    escape such as `\xff`, is refused (`sql_not_utf8`). Write the bytes as `x'ff'` in the SQL, or
    give them as a parameter, `t.Blob{ .bytes = ... }`. An escape that makes UTF-8 builds as
    before. A Zig route whose text for a missing query parameter holds such bytes still builds,
    and its request takes two trips.

- [#286](https://github.com/hireAlanAyala/kissly/pull/286)

  What your application deletes is written over in the database's file. Before, a deleted row,
  and a text that an update replaced, stayed in the file until something else took its place, and
  was copied into backups. This is not a promise for every row: SQLite can leave a stray copy of
  a few in the file, and so in a backup. What else still holds them: backups made before, the
  server's log of saves (`site.db.wal`), and `site.db-wal` until the server stops. In a database
  that you have already, `VACUUM` clears what was deleted before.

  The log no longer prints what a visitor sent in two places: the query of an address that no
  action takes, and the text of a body that is not JSON. It says their size, and where the body
  stops being JSON. In Rust, an action's data that is not of its struct is said by the field and
  the kind of value, without the value.

  Kissly's database code is SQLite 3.53.4. It was 3.49.2, built with the header of 3.53.0.

  - A rare fault that could lose saved writes, or damage your database, is gone. It needed
    another program to write to your database at the same instant as one was copying its newest
    writes into the main file (a checkpoint). A server alone could not meet it, and `kissly backup`
    could not cause it. SQLite's makers fixed it in March 2026 (https://sqlite.org/wal.html, "The
    WAL-Reset Bug").
  - A server whose SQLite is not the version it was written for no longer starts.
  - May change what you see: a number with a fraction that SQL turns into text
    (`0.1 + 0.2 || ''`) has up to 17 digits, not 15. Numbers that stay numbers are the same. An
    index on such a text was filled with the old digits: if you have one, run `REINDEX <index>` in a
    migration.

- [#285](https://github.com/hireAlanAyala/kissly/pull/285)

  The rest of the Rust adapter, for us and not yet for others: workers, crons and the actions a
  worker names, `kissly new --rust`, `kissly check`, and the build's errors in Rust's words.

  - What the Rust compiler says of your code is shown at your line, without our build's steps.
  - A row or an action's data may be a struct of another file, brought in by its own name:
    `use crate::list_items::ItemRow;`. Another way of naming it is refused by what is written.
  - `html!` takes a list of markup, a page's values are lent (`page.sig(&[("name", &name)])`),
    and `usize`, `u64` and `isize` are parameters, checked when given.
  - A worker may return `Result<Named, RunFailed>`: an error that leaves by `?` fails the run
    and says its file and line.
  - A Zig project's process that cannot start leaves its reason with the server, as a
    TypeScript project's does. In TypeScript, a worker written as an arrow function that named
    no action is said at its own line.
  - Under `kissly dev`, a save of browser code that does not compile leaves the handlers that
    run able to start again. They were refused ("build mismatch") until a save compiled.
  - Two rules of the adapter kit are still not met, and the report says which
    (`packages/kit/reports/rust.txt`). Not yet: packed files.

- [#285](https://github.com/hireAlanAyala/kissly/pull/285)

  **Breaking: a worker must name an action when it is done.** That action is where you tell the
  person that it worked or did not, and where you write in the database that it finished.

  - The build refuses a worker that names no action (`worker_names_no_action`).
  - A run that returns without naming one has failed. Its `// failed` action runs, with
    `ended: "threw"` and the reason "returned without naming an action". It used to count as
    done, and nothing ran. The outside work may have been done all the same.
  - What to add: an action for each way the worker can end, "nothing to do" among them, and its
    call before that `return`.

    ```ts
    if (!person) return action.reminder_not_wanted(ctx.id, {});
    await mail.send({ to: person.email, key: ctx.data.key, signal: ctx.signal });
    action.reminder_sent(ctx.id, {});
    ```

    ```ts
    // [prefetch] .reminder_sent
    export function prefetch(ctx: PrefetchContext, db: PrefetchDb) { return {}; }

    // [handle] .reminder_sent
    export function handle(ctx: HandleContext, db: WriteDb) {
      db.execute("UPDATE reminders SET state = 'sent' WHERE id = ?1", [ctx.id], { rows: 1 });
      return "ok";
    }
    ```

    In Zig the call is `t.action.reminder_sent(ctx.id, .{});`.
  - A failure action that asks for the worker again by itself can send a second mail. Save the
    key in the row, and count the tries (`docs/guide/workers.md`).
  - In Rust `Named::none()` is gone: a worker returns what an action makes.
  - The adapter kit holds every language to it (`says-worker`).
  - Log entries of runs that named none, written before this, are still read.

- [#284](https://github.com/hireAlanAyala/kissly/pull/284)

  A page of a large application is served as fast as one of a small application. The server and
  the TypeScript handlers tried the routes one after another for every request, so with 900
  actions the last list page gave a third of the requests a second that the page of the first
  `GET` route gave (15,782 and 48,479). Now each looks the route up, and where it is among the
  others makes no difference (58,029 and 57,185). Every address goes to the action it went to
  before. Rust's handlers still try each in turn.

- [#283](https://github.com/hireAlanAyala/kissly/pull/283)

  The build takes ordinary code it refused. Each of these is now yours to write:

  - any comment under an annotation. A misspelt directive (`// mtach POST /orders`) is still
    an error.
  - a function of your own called `fetch`, `worker` or `action`, and calls of it.
  - `import type` and `export type` from `kissly`, in any form.
  - a prefetch that returns its queries in another order than it makes them. One query returned
    under two names is still an error, now `prefetch_query_twice` (it was
    `prefetch_order_differs`).
  - type parameters on an action's function, unless they hold a `(`.
  - `while (true)` or `for (;;)` with no `break` as the end of a handle.
  - `db.query<Item>(...)`, and `db` and `.execute(...)` on two lines.
  - a count that is computed: `{ rows: ids.length }`, in Zig `.{ .rows = n }`. It must still be
    said, and a number that can be no count is still an error.
  - in Zig, `const worker = t.worker;` and `const action = t.action;` at the top of a file.

- [#282](https://github.com/hireAlanAyala/kissly/pull/282)

  Under `kissly dev`, a save of a page's own code (`on…`, `{{ }}`, a `<script type="kissly">`)
  compiles no server: it takes what a save of a page's text takes. Each such save compiled the
  whole server, for two numbers in it. A deployed server is as it was: what it serves is compiled
  into it.

- [#282](https://github.com/hireAlanAyala/kissly/pull/282)

  Under `kissly dev`, another name for an action's file, or for the function under an annotation,
  compiles no server: the server reads neither.

- [#279](https://github.com/hireAlanAyala/kissly/pull/279)

  What a handler or a worker answered is kept when its process ends right after. On a busy
  machine a request whose answer was ready could be told that it failed, with nothing saved; now
  it is saved and shown, once. And a Zig worker whose read failed is always told why
  (`db.query: ...`): at times its failed action was given only that the process had ended.

- [#277](https://github.com/hireAlanAyala/kissly/pull/277)

  In Zig, SQL is known before an action runs.

  - May stop a build that passed, in Zig: SQL made while an action runs, in any call that takes
    SQL, in a helper too. Nothing a visitor types can become part of a statement. The error says
    what to write: the SQL as text, each value as a parameter, `comptime sql: []const u8` in a
    helper that is given SQL.
  - May stop a build that passed, in Zig: the SQL in a helper is held to your tables and to the
    other rules on SQL, as an action's own is. A helper is any function given a `*t.Storage`, a
    `*t.Db` or a `*t.ReadDb`.

- [#276](https://github.com/hireAlanAyala/kissly/pull/276)

  `kissly check` and `kissly repl` make a project's database once, and begin each test with a
  copy of it. Each test made it anew before, and once more for `audit.txt`, and a schema of twice
  the tables took four times as long to make. What a server's start reads to see that nobody
  changed the tables now takes one look at them, not one for each table. Tests that begin from
  kept rows are given copies too: the later migrations run on a kept file's rows once.

- [#274](https://github.com/hireAlanAyala/kissly/pull/274)

  Two statements in one call are refused when they run too, and not only by the build. SQLite
  runs the first and says nothing of the second, so a write after a `;` was lost in silence
  where the build could not read the SQL. In the reference shop's server, a read that fails is
  no more taken for a row that is not there, and a whole number past SQLite's no more stops it.

- [#273](https://github.com/hireAlanAyala/kissly/pull/273)

  A Zig project of more than about 35 actions builds. It stopped in the compiler, with an
  error from inside Kissly (`evaluation exceeded 1000 backwards branches`), though a project
  may have 1,000. What a build of that size takes is in the guide to Zig.

- [#271](https://github.com/hireAlanAyala/kissly/pull/271)

  The rest of the faults TigerBeetle mended after we copied its files, each taken or refused with
  its reason (`docs/internal/decision-divergences.md`).

  - `create` and `start` refuse a data folder inside the project also when the server's file was
    replaced just after it was started, as a build or a deployment does. The data could be made
    where the next deployment deletes it.
  - A flag's number with a zero before it is refused and says so: `--port=03000`.
  - The file of a `trace` can be written by the server's user alone, whatever the umask. Others
    can still read it.
  - `check` holds its time limits for a worker's code by a clock nobody sets. The time of day
    changed during a run could end it early, or have it waited for much longer. `dev` does the
    same for `--timeout` and for saying that handlers are slow to start.
  - `benchmark --against` builds the earlier version also when Kissly was updated after it was
    started. It ended with `error: FileNotFound`.

- [#268](https://github.com/hireAlanAyala/kissly/pull/268)

  The build refuses in a Zig project what it refuses in TypeScript, and a failure's words are
  for both.

  - May stop a build that passed, in Zig: a list with no `LIMIT`, or one that is not a number;
    `INSERT OR REPLACE`; SQL that is too long; fewer or more values than the SQL has parameters;
    the clock, randomness, a wait, the disk or the network in a handler's own code; a packed
    file deleted outside a handle. The rules on SQL hold for Rust too, but the count of values.
  - May stop a build that passed, in every language: `unixepoch()`, `date('now')` and the like
    in an action's SQL. The server refused them already, each time they ran. A worker's query
    may ask the time.
  - A failure at run time is said in words for any language: "it stopped with an error", not
    "it threw".
  - A write that does not say its rows is shown again as you wrote it, with the option added.
  - A misspelt status is one error, at the word in the handle, with the place of the render's.

- [#266](https://github.com/hireAlanAyala/kissly/pull/266)

  What writing the Rust adapter found missing, for whoever writes the next one.

  - `packages/kit/ADAPTER.md` says where to begin, what each field of `adapter.json` is for and
    what the kit gives a command.
  - `packages/core/serve.c` is an adapter's whole loop in C, for requests and for a worker. The
    transfer test runs it as it is.
  - The kit names no language any more: an adapter lists the flags its language's build needs of
    the scanner (`app.scan`).
  - A `bool` is a value in Rust too: a parameter is 1 or 0, and a column read as a `bool` takes 0
    or 1 and refuses the rest. Shared vectors hold every language to it.
  - What to do about a failed request is said in words for any language. It showed every project
    TypeScript's spelling.
  - A handle in Zig or Rust that calls its `db` by another name is built as the write it is. It
    was built as a read, in silence, and its saves were refused when it ran.

- [#265](https://github.com/hireAlanAyala/kissly/pull/265)

  A project in Zig can take in a plugin: a whole feature, its actions, tables and tests,
  copied into `plugins/<name>/` (`docs/guide/plugins.md`). There is nothing to register and
  no new command. To take it out, delete the folder.

  - `build`, `start`, `create` and `dev` read `plugins/` as they read `src/`. Workers, crons
    and packed files of a plugin work as the project's own, and an error names the plugin's
    file and line.
  - `check` plays each plugin's tests after the project's, and plays one of them by its path.
    A project's test can play a plugin's list of steps.
  - Refused: an action, worker or cron that does not begin with its plugin's name; a folder's
    name that cannot begin one; an action in `plugins/` outside a plugin's folder; an action
    of a plugin in another language than Zig; any plugin in a project that is not in Zig; two
    lists of steps of one name.
  - A plugin asks for what is the project's in a file `yours.zig`. Until it is written, the
    build stops and says which file to write.
  - Work of a worker that was taken out is named at the next start only when it never ended.
    The start used to name runs that were done too.

- [#264](https://github.com/hireAlanAyala/kissly/pull/264)

  The build's errors speak the language of the file they are about, and a newcomer's commonest
  mistakes say what was meant.

  - In a Zig project, help shows Zig and not TypeScript. What Zig's compiler says of your code
    comes without the steps and commands of our build.
  - New refusals, each of something that did nothing or failed at the first visit: client code
    that puts a value into a name nothing declares and nothing reads; an action's name with a
    space in it; one row used as a list after it is taken out of `ctx.prefetched`.
  - A misspelt signal or status says "did you mean".
  - Under `kissly dev`, an address that no action takes is answered with the action that takes
    it by another method, or the addresses there are. A server users reach says no more than
    before.
  - `kissly check` keeps what a worker's own code prints, in a file that the run names.

- [#263](https://github.com/hireAlanAyala/kissly/pull/263)

  A project whose actions are all in Rust builds and is served: `kissly build`, `create`,
  `start --development` and `dev`. The first part of the Rust adapter, for us and not yet for
  others.

  - The build reads the lifecycles of `.rs` files, and compiles them with the Rust on your
    machine. They run in a process beside the server, as Zig's and TypeScript's do.
  - Two rules of the adapter kit are not met yet, and the report says which
    (`packages/kit/reports/rust.txt`).
  - Not yet: workers, crons, packed files, a page with a script of its own, `kissly check`,
    `kissly new --rust`. The build refuses a worker or a cron in Rust by its name.

- [#259](https://github.com/hireAlanAyala/kissly/pull/259)

  Breaking for TypeScript projects: `pack.delete` is now `packDelete(name, options)`, a
  function of its own, imported from `kissly`.

  - What it does and its arguments are as they were: `packDelete(contract.file, {})` in the
    handle that deletes the row. `pack` is a function and nothing else.
  - There is no alias. The build names the change (`pack_delete_renamed`) and shows the import
    and the call to write.
  - Zig's `t.pack_delete` is unchanged. The list every SDK is held to
    (`packages/vectors/surface.json`) has one name for both, `pack_delete`.

- [#256](https://github.com/hireAlanAyala/kissly/pull/256)

  A whole project can be written in Zig (`docs/guide/zig.md`): `kissly new --zig`. Its actions
  run in a process beside the server, as TypeScript's do. The adapter works and is not official.

  - Requests, sessions, signals, live pages, workers, crons and packed files.
  - `build`, `dev`, `check`, `repl` and `replay` take a Zig project.
  - A read takes one trip when the build can read what its prefetch asks; the build says why
    when it cannot.
  - A read that fails in a worker ends its run there, as failed, so a worker never takes a
    failed read for a missing row. Its process ends with it, and says so first
    (`sidecar_leave`), so that the server gives it no other run. After a run that failed, any
    process is given its next one at most a tick later.
  - Under `check` a Zig worker has no stand-in clock and is given no packed file.
  - The adapter kit's `benchmark` rule is not met yet: that comparison is not written for Zig.

- [#255](https://github.com/hireAlanAyala/kissly/pull/255)

  `kissly check` no longer misses a mistake in a project where a handler ends its own
  process. It asks calls again in a second process, to find a handler that remembers, and did
  so only for runs that reached their end; most of such a project's do not.

  - A shortened run is confirmed on a new process before it is written as a test.
  - Up to eight runs that made a mistake are tried before it is said to have come once.

- [#254](https://github.com/hireAlanAyala/kissly/pull/254)

  The adapter kit, third part: four more rules are checked (`packages/kit/ADAPTER.md`).

  - `memory`: served 360,000 requests, the floor of the processes' own memory does not grow
    over the second half by more than 64 bytes a request. Part of a long run only
    (`zig build test-kit -Dkit-long`, which CI runs); a short run prints NOT CHECKED for it.
  - `behaviour`: 64 requests of the kit's own seed get the answers the kit keeps
    (`packages/kit/app/answers.txt`), byte for byte.
  - `tree`: what the build reads out of an adapter's copy of the kit's app is what the kit
    keeps (`packages/kit/app/project.txt`).
  - `one-list`: the kit asks the check of the one list, which reads an SDK by its language's
    compiler. A kept exception is not met like any other difference.
  - Breaking: the TypeScript SDK no longer exports `matchRoute`. The server matches the
    address and an action reads `req.params`, so no action needed it.
  - Still NOT CHECKED: `everything` (a worker, a cron, a live page and a packed file in the
    kit's app) and the message rules.

- [#253](https://github.com/hireAlanAyala/kissly/pull/253)

  A message between the server and a handlers' process has no checksum any more, so neither
  side reads every byte of a page twice for it. Protocol 32: the SDK and the server are of one
  version, and a process of another is refused when it says READY.

  - What is still checked, by the core and by the server: that an answer is of the request it
    is given for, that its length is inside its area, that a request's answer has no byte
    left over or missing.
    `docs/internal/sidecar-protocol.md`, "What is checked", has the list.
  - **What is given up:** a native library in the application's process that writes where it
    may not can change an answer in the microseconds before the server reads it, and nobody is
    told. The checksum refused that. The same library can change the answer earlier, which
    nothing ever saw. It is written in what Kissly promises about the database (promise 18).
  - The words that held the checksums are reserved and zero. No other offset moved.
  - The transfer test says which of its faults only its own compare of every byte sees, lists
    them at the end of a run, and has two more of them: a byte written over after the copy, in
    an answer and in a worker's result.
  - The READY frame on the socket, the log and the failure record keep their checksums.

- [#252](https://github.com/hireAlanAyala/kissly/pull/252)

  The adapter kit, second part: the kit asks an adapter's own loop. It starts the kit's app
  as a server starts it and is its server over shared memory, so what only a real process
  can get wrong is asked of every language (`packages/kit/ADAPTER.md`).

  - Every lifecycle says what happens next, asked by a run: a route, a handle or a render
    that says nothing, a status of no characters, an error that escapes. Where a language
    cannot write such an action the report says "refused", and only when the kit wrote it in
    a copy and saw the build refuse it with the message the adapter names.
  - Over shared memory: the same answers as over the replay pipe; with nothing to do, under
    a fifth of a processor, and an answer to the request after; 2000 requests with a CALL
    out in every slot at once; a bug that ends the process fails only its own request; the
    CALLs given at READY are answered, a killed process's successor starts, and a process
    ends with its socket and leaves none of its own behind.
  - An adapter names a `serve` command for the kit's app in `adapter.json`, beside `build`
    and `replay`. The app has two more actions, `say_nothing` and `end_process`.
  - When a build command of the kit's fails, its words quote the first error it wrote and
    name a file with all of it, kept a day.
  - Still NOT CHECKED, and deferred: memory over a long run, the app's shared tests, two
    languages' builds compared, workers and live pages in the app, the one list of names.

- [#251](https://github.com/hireAlanAyala/kissly/pull/251)

  A submission Linux refuses for now no longer stops the server for good. When
  `io_uring_enter` answers EAGAIN (no memory for the request) or EBUSY (completions it could
  not post), TigerBeetle's IO, which is ours, waits for one completion and tries again. With
  every client waiting for an answer whose send is in the refused submission, none comes: the
  server answered nobody and read no signal until it was killed (seen with the errors
  injected, before and after "answers leave together"). It now takes the completions that are
  there and tries again, after 1 ms when there were none, and panics after 5 s of that, so
  that it is started again (`flush_submissions`, `src/dte/io/linux.zig`).

- [#251](https://github.com/hireAlanAyala/kissly/pull/251)

  Answers that are ready together leave together. An answer is no longer sent by a call of its
  own: its send is queued on the ring, and the server gives Linux what it queued when a look or
  a tick ends, in one entry (`IO.submit_queued`). On a rented machine with two processors and
  64 connections: pages 21,500 to 26,300 a second, saves 14,200 to 15,900, nine pages to a
  save +17%; one connection alone the same.

  - An answer's and a stream's first send is always the ring's (`Connection.send_queue`), and
    its end is told only by its completion. `set_response` returns nothing; the branches for an
    answer sent within the call are gone, for streams too (`Connection.Sent`).
  - A lone answer is not held back: every look, tick and wait ends by submitting, and nothing
    is entered when nothing is queued. The simulated IO stops a test in which an operation is
    queued and the IO runs again before it was submitted.
  - A full submission queue loses nothing: `submit_queued` goes round until the ring's list of
    operations that found it full is empty.
  - A request written behind another on one connection is read when the answer before it is
    sent, no longer inside the pass that answered. `dispatch_request` asserts it is not entered
    from inside itself, and the drain's bound is tighter for it.
  - Files and the refusal of a request over a limit are sent as before. macOS is unchanged: it
    always sent this way.
  - Why, the rules for a send in flight, and what was measured:
    `docs/internal/decision-answers-together.md`.
  - 8 requests are in flight at once, where 4 were (`pipeline_slots_default`,
    `build_project.zig`; the repository's own build takes the same). With answers leaving
    together more in flight means larger groups: pages 26,300 to 28,200 a second, nine pages
    to a save +8%, saves and their slowest 1% the same. What ships, both changes against
    neither: pages 21,538 to 28,221 a second, saves 14,175 to 15,410, nine pages to a save
    18,720 and 2,079 to 23,747 and 2,639; a server holds 52.3 MB where it held 47.5. 16 was
    measured and not taken: a save among pages then waits 15 ms, not 2
    (`docs/internal/decision-runtime-topology.md`).
  - Keep-alive or close is decided once, when an answer's header is written
    (`Connection.after_decide`), files included, and only read when its send ends. Asked again
    there, a stop begun in between closed a connection just told keep-alive, and the request
    its client had already written was read by nobody (17 stops of 20 under full load). Such a
    connection is now read for the stop's 100 ms from its own last answer
    (`Bounds.stop_let_go`).
  - A large page is not refused while a buffer is on its way back. A send holds its large
    buffer until its completion is run, so the answers of one look could hold all 8 though
    every client read at once, and the next was refused (16 of 145,215 pages of 129 KB). The
    look for answers now stops when none is free and one is with a send the IO has not run on,
    and goes on after the IO, the answer that waited first. The IO runs at once and the wait
    is that one pass (`IO.passes`): a buffer whose send is not over after it is a slow
    reader's and is waited for by nobody, so a send that never completes ends one look early,
    once, and holds no answer back. No memory.
- [#250](https://github.com/hireAlanAyala/kissly/pull/250)

  A TypeScript action says everything it means, in the words every language has
  (`docs/internal/decision-phase-returns.md`).

  - Breaking: a field of a handle's answer that Kissly does not read is refused. An answer
    is its status and, beside it, `keep` and `session`. Before, `return { status: "ok",
    order: id }` dropped `order` without a word, and a `session` spelled wrong signed nobody
    in. The build refuses a field written out in the handle
    (`handle_answer_field_unknown`); the SDK refuses any other when the handle returns, and
    the action fails in the handle's name. A request pays one look at the names of the
    object its handle returned, and nothing when it returns its status alone.
  - A lifecycle that says nothing fails its request at run time, in every language, as
    before: a route that returns nothing, a handle with no status, a render that writes
    nothing, an error nobody catches. The build does not read a lifecycle for a `throw` or
    an empty `catch` (two checks that did were on this branch for one commit, and are out).
    What nothing sees: a `catch` that hides an error and then answers `"ok"`.
  - The `throw new Error("unreachable: " + ctx.status)` that ended every render is gone from
    the examples, the template and the guide, with no line in its place: the build holds a
    render to every status of its handle, and a render that writes nothing fails the
    request and says so.
  - Every route of the examples, the template and the guide that reads a body settles one
    that is not JSON itself, `try { sent = JSON.parse(req.body); } catch { return null; }`.
    Before, such a body made the route throw and was recorded as a failure of the
    application, which any visitor could cause. The build follows a body parsed this way
    as it followed `const parsed = JSON.parse(...)`, so those actions still answer in one
    trip.
  - Breaking: every action writes its `handle`. Before, a `// [handle] .name` with no
    function under it answered `"ok"`, which a reader had to know. The build refuses it
    (`handle_left_out`) and shows the line: `export function handle(): string { return
    "ok"; }`. The generated table has no `handle: null` any more, and the SDK refuses one. A
    request whose handle was left out now runs one function that returns a word.
  - Breaking: the rows a write changes are an option of the write,
    `db.execute(sql, [...], { rows: 1 })`, or `{ rows: "any" }`. Before, they were said
    after it, `.expectRows(1)`. Every write gives its options, last, `{}` when it has
    nothing to say, as an `INSERT` of one row; `db.execute` returns nothing. The build
    refuses `.expectRows` (`write_rows_after_call`) and options left out
    (`write_rows_unstated` when the write can miss, `call_argument_left_out` when it
    cannot), each with the line to write. The SDK refuses the same at the call, and an
    option it does not know: `{ row: 1 }` would have checked nothing. What is sent to the
    server is unchanged. A request pays one look at the options' words per write.
  - Breaking: a signal's first value from the server is written as it is,
    `sig title = ${note.title};`. Before, the developer called the SDK's encoder,
    `${value(note.title)}`, and the build refused the line without it. Now the build writes
    the encoder round the value in the copy that runs, and imports it there from
    `kissly/build`, a file of the SDK no action imports. `value` is gone from the SDK. The
    build refuses a call of it as a signal's first value (`client_sig_value_call`) and
    shows the line to write; it refuses a value written as what no signal holds, `${null}`
    (`client_sig_value_type`). A value the build cannot see the type of is refused when the
    page is rendered, in the signal's name: `sig list: its first value is null`. Before,
    the type of `value`'s parameter showed an object or an array in the editor; now only
    the run says it. A request pays what it paid: one call of the encoder for each such
    signal. The encoding is one path for every language (`src/client_build.zig`,
    `encode`); a language's reader says how its encoder is called.

- [#246](https://github.com/hireAlanAyala/kissly/pull/246)

  The adapter kit: one set of rules, one small app and planted faults that every language's
  adapter is run against, and a report that says what an adapter meets and what it does not
  (`./zig/zig build test-kit`, `packages/kit/ADAPTER.md`). TypeScript is the first through it.

  - A report counts apart what is met, NOT MET, NOT CHECKED (the kit has no test yet),
    declared by the author, and not run. What an author says of an adapter is shown as
    declared, never as met. Every rule the kit checks has a copy of the app or of the adapter
    with a fault planted, and the kit's own run fails when it misses one.
  - Checked today: the bytes of the shared vectors, the same answers over the replay pipe on
    every run, nothing of one visitor reaching the next, a request after one that failed,
    nothing left behind on a context, the limits and one past each, CALLs that cannot be
    read, and what a route may return as its id.
  - The protocol: a CALL is exactly as long as its fields say. One that is shorter, or has
    bytes left over, cannot be read, and no action runs
    (`docs/internal/sidecar-protocol.md`). The simulation holds the server's own CALLs to it.
  - TypeScript: a CALL cut short or with bytes left over is refused as one that cannot be
    read, in a request's first trip and its second, in a worker's CALL and in the rows a
    worker's query is answered with. Before, some were answered as if whole.
  - Breaking, TypeScript: the contexts given to handle and render, `random`, the write `db`
    and the empty rows are sealed or frozen. A field set on one of them throws in a project
    that is a module, where it used to stay for the next visitor's request.
  - The server: a worker's QUERY with bytes after its last parameter is not run, and the run
    fails. A QUERY whose parameters are cut short or of an unknown type fails the run too,
    where it was answered as a query that failed.

- [#241](https://github.com/hireAlanAyala/kissly/pull/241)

  The TypeScript SDK's loops are JavaScript's own, and the native code under them is one call
  of the core each: take a CALL, finish it. Handlers are as they were.

  - A process of requests takes a CALL, runs its handler and finishes it (`ShmClient.poll`,
    `packages/ts/src/shm_client.ts`), where the native code used to walk the slots and call
    JavaScript back. A handler that throws finishes its CALL with nothing at once, in a
    `finally`. The native code calls no JavaScript any more.
  - A CALL is known by its ticket, the number the core gave at the take, for requests and
    for a worker's runs alike: `take`, `finish`, `stopped`, `query`, `reply`, `collected`,
    `waitMs`. The native code keeps no table of runs. A ticket that is finished, or that the
    process never had, throws and reaches nothing of the shared memory.
  - How long an idle process waits between looks is the core's to say (`idle_ms`,
    `src/sidecar_core.zig`), for both roles. The two copies of that rule in JavaScript are
    gone; the numbers are the same.
  - At open the native code is also told the version of its calls that the JavaScript makes
    (`nativeAbout.calls`), and refuses another's in the sentence that names the protocol.
    JavaScript refuses native code that has no such calls in like words.
  - A region's handle is an address the native code looks up among the regions it has open
    before it reads it: one that is closed, or that another addon made, is refused unread.
  - Two things a worker's process could say are gone, and one answer changed. Everything
    else is equal to the byte with the code before, by `handoff-compare`.
    - A QUERY has no number and a call names no slot or assignment, so a wrong number, and
      a run nobody was given, can no longer be said. The core counts a run's QUERYs itself,
      which `src/dte/shm_process.zig` tests ("a run's queries: one at a time ...", "... the
      one past the most ..."); the comparison leaves those steps out for both sides.
    - `collected` asks whether the server took back the slot of the run the process
      finished last in it: true once it has, false until then, and false for any other run
      the process took. `workerHeld`, which it replaces, threw for a run that was not the
      newest taken in its slot. A worker host asks only about its last run.
    - A run that asks more QUERYs than it may throws an `Error`, not a `RangeError`. The
      words say the same.
  - An answer that does not begin with its CALL's request id is said on standard error by
    a process of requests only, which the server ends for it. A worker's process is not
    ended, and its throw says it. With a real server the sentence stood in the log on the
    line before the server's own, in 42 of 42 starts with the log in a file. It is lost
    when standard error is a pipe that is full or closed, as the server's own lines are.
  - A request costs as many instructions as before (9,317 against 9,287 for a small one in
    a poll of eight, 31,923 against 31,913 for a medium one; a poll that finds nothing
    1,013 against 1,744), and a worker's run fewer (19,240 against 35,382, small). The
    handle and the CALL's words are read in the cheapest way Node-API has, and a request's
    `take` copies the args alone.
  - Each rule of the new calls has a test that was seen to fail with the rule broken, in
    `packages/ts/test/shm_poll_test.ts` and `worker_slot_test.ts`.
  - An attack on this change planted 27 faults; eight were caught by no test, and each has
    one now or is named here. The two loops a process runs all day are held, look by look,
    to the wait the core said (`startPolling`, and the worker host's `loop` and `freed`),
    with the timers in the test's hands. A query after a run's function returned is refused,
    and a full poll leaves no wait, each by a test that fails without it. Not tested: a
    CALL that cannot be copied for want of memory is finished with nothing.
  - One thread of a process reaches the server's shared memory, the first that loaded the
    native code: its table of open regions has no lock, and the core's close refuses a
    core another thread is in. Another thread loads it all the same and renders pages
    with it (a test runner's threads do), and is told so in a sentence by any call that
    would open or use a region.
  - What is thrown for an answer to another request names the request id the take gave,
    not the one in the caller's `call`, which JavaScript can write over. The core goes by
    the ticket: the answer of the ticket's own CALL is stored whatever `call` says.

- [#240](https://github.com/hireAlanAyala/kissly/pull/240)

  After somebody signs out, Back no longer shows their private pages. The browser showed them
  whole and did not ask the server.

  - An answer that changes who is signed in tells the browser to forget the pages it kept
    (`Clear-Site-Data: "cache"`), and every page says it was made for one cookie
    (`Vary: Cookie`). There is nothing to write in a project.
  - While somebody stays signed in, Back works as before and asks nobody.
  - A handle that revokes the user signed in on the browser that asked (`{ revoke: ctx.user }`)
    signs that browser out in the same answer. It was signed out at its next request.
  - A live page holds at most 65,009 bytes. It was 65,041. A page an action answers with, on
    a page of the engine's, has 32 bytes less too, felt only by one near the limit with many
    line breaks: 16,323 empty lines fit, 16,327 did.

  `kissly benchmark`: how long each action of your application takes under a program of
  yours, and which actions got slower since an earlier commit.

  - **Breaking:** `kissly benchmark` was refused as a command that is gone. It is a command
    again, with other flags: `--against=<commit | none> --rows=<backup | none> --rounds=<n>
    [--slower=<percent>] -- <program>`. All but `--slower` are always given.
  - The program is a program that sends HTTP. It is given `ADDRESS` and `DATABASE` in its
    environment, runs once a round, and each action it asks for gets a line: the time half
    of its requests stayed under, the time 99 of 100 did, and the queries' part. The time is
    the server's own, from taking the request up to writing its answer.
  - With `--against=<commit>` the application as it was then is built beside, once, and
    every round runs both. An action is `SLOWER`, `faster`, `the same` or `cannot say`, with
    the reason. A machine that is busy makes the answer `cannot say`.
  - An action is judged by its requests that were alone with the server: a request's time
    holds its wait behind others sent beside it. A program that sends one request after
    the other has each action judged; one that sends several at once gets one line, `all
    together`, and no action named.
  - No action is judged when the two versions were not sent the same requests, when
    requests failed, when its answers are not the same by status and size, or with one
    round. An action whose slow end (99 of 100) is slower is never `faster` or `the same`.
    Requests that reached no action are counted in a line.
  - An action is called `SLOWER` only when it is slower too with its own requests sent by
    themselves, which the command does after the rounds: an action nobody changed is
    answered slower after a slow one, and its row says `slower among the others`.
  - `99 of 100 under` is of all of an action's requests. An action is not `the same` when
    its 99 of 100, or what one request took with all counted, was slower in every round;
    a `cannot say` row shows its times.
  - A rate with some rounds `at least` is judged by the others, and says of how many.
  - It ends with 1 when an action is slower by more than `--slower`, with 0 only when every
    action with 1,000 requests was judged and none is, and with 2 otherwise: the last line
    names what was not judged. After the first run it says about how long the rest takes.
  - The server runs on a copy of the rows, as a trial: no cron and no worker runs, your data
    is not written, and the copy is deleted after, also at Ctrl-C. After `kill -9` the copy
    stays in the temporary folder until the next `kissly benchmark`, which deletes it: only
    a folder that holds the file the command wrote in it, never one by its name alone.
  - The copies may be in memory or in a container (`/tmp` on most machines): the rule that
    data is on a disk is for a site's. The writes' line then says where the data was.
  - Ctrl-C says `stopped` at any moment. A program that does not end in 5 seconds is killed,
    with what it started.
  - An earlier commit is taken whole, from a project in a subfolder of its repository too,
    and with files marked `export-ignore`. A build of one that another `kissly benchmark`
    is using is neither rewritten nor deleted.
  - Requests the server gave up on are counted in a line `failed:` and are in no time.
  - A trial gives the place of a worker it does not run back at once, and no longer up to
    10 ms later: actions that ask for a worker were refused for room (`no_room`) on a trial
    under a load a site takes.
  - It warns before the first round when the computer is not quiet: how many processors
    other programs use and which programs (by name, at most three), a battery, processors
    held at a lower speed, a virtual machine whose host takes its time. A line `disturbed:`
    at the end names the rounds others disturbed. It is a warning: no exit code changes.
  - The built servers of earlier commits are kept in the cache, four at the most; the ones
    used longest ago are deleted.
  - After the table, the most requests a second this machine served, in three lines: `reads`
    (the program's GETs, played over and over for a second), `writes` (its other requests,
    once, on a fresh copy of the rows) and `the mix` (all of them, once). The program's
    requests are kept on their way to the server and played back as fast as it answers, each
    visitor's in their order, with the sign-in codes and ids the server drew the first time.
    A figure is given only when the answers were the program's, by action, status and size;
    it is `at least` when the server was not the limit, with the reason; `--slower` and the
    exits hold the three too. With `--against=<commit>` the program runs once more for each
    version, before the first round and not counted.
  - `ADDRESS` names a forwarder of the benchmark's, not the server. The times of the table
    are still the server's own.
  - A development server with the published key takes two more commands on its admin
    socket, for the benchmark: `answers_counted <file>` and `references_given`. A site's
    server, and any server with a key of its own, refuses the second and never reads the
    header `Benchmark-Reference`.
  - The metric lines `requests_by_operation` and `requests_by_status` are gone: the server
    counts its answers by action and status together.
  - The main help says `replay` in one line, to keep its 30 lines.
  - Guide: `docs/guide/benchmark.md`. Why: `docs/internal/decision-user-benchmark.md`.

  What two attacks on the core and its library found, mended. The protocol and the memory's
  layout are unchanged.

  - `sidecar_wait` never returned in a process with a timer signal shorter than its wait: it
    began again with the whole time at each signal. A signal now ends the wait, with `OK`.
  - The archive gave the program it was linked into its own `memcpy`, `sin` and 470 more
    names in place of the C library's, and on ARM a stack guard that is a constant. It now
    shows the `sidecar_*` functions and no other name; `zig build test-transfer` counts them.
  - `SHM` set and empty stopped the process on an assertion, and a path in `SHM` was opened.
    Both are refused in words. `sidecar_open` waited without an end for a server that did
    not accept; it is refused after five seconds.
  - Every check the core makes of a word another process can write stops the process with a
    line of its own, in every build mode; four were assertions, gone from a fast build. An
    assignment that is no multiple of 128 is stopped at its take.
  - The descriptor the core gives to poll, closed by the adapter, stopped the process with
    "reached unreachable code". It has a line that says what happened.
  - The header says what it did not: link the library once in a process, keep no frame past
    its core's close, a take replaces what its frame held, and what a program that forks
    does instead.
  - Tests that were missing: every reason `sidecar_reply` answers `BROKEN`, the statuses
    `QUERIES_SPENT` and `REFUSED`, `sidecar_open_region` and `sidecar_counters_read` from C,
    a ticket kept across a server's restart through the library, the finish's check of the
    slot's owner, and the server's check of an answer on its own copy. The library's Zig
    tests also run built as it ships.

- [#237](https://github.com/hireAlanAyala/kissly/pull/237)

  A first build downloads the Zig compiler again, and no longer waits for ever for a source that
  is silent. The one mirror it asked first is gone.

  - Three mirrors of Zig's own list are asked, then ziglang.org. The archive's SHA-256 is checked
    whichever gave it, as before.
  - A source that sends nothing for 30 seconds is left for the next, and a warning says so. A slow
    network that keeps sending is let finish.
  - `zig/download.sh` and `zig/download.win.ps1`, for Kissly's own source, do the same.

- [#236](https://github.com/hireAlanAyala/kissly/pull/236)

  A site that packs files no longer stops when another program holds the database's lock for over
  a second, or the disk is full, as a worker that named no action ends.

  - The write that lets that worker's files go has no save round it. Its refusal was taken for a
    transaction that SQLite had ended, and the next save stopped the server with an assertion.
  - Now the server runs on and the write is owed: it says one line, ends saves as after a save that
    met the same, and makes the write later, no sooner than a second on and not while saves are
    refused. A lock that is kept is waited for once.
  - The server's six other writes of this kind are in a save's transaction and were right: each is
    now tested under another program's lock and in a database that cannot grow.
  - `docs/internal/decision-database.md`, "A server that takes no saves", has each write.

- [#235](https://github.com/hireAlanAyala/kissly/pull/235)

  The reads of one tick are of one state of the database, and take SQLite's lock on its files
  once: a query by itself took and let go that lock, two `fcntl` and an `fstat`, which under load
  was about two fifths of the server's time for a page.

  - The storage keeps one statement of its own stopped at its row, from the first query outside a
    transaction (`Storage.reads_hold`). It lets go before every transaction and every write, when a
    mutation takes its turn, at the tick, and before the server waits: at most one tick.
  - Every save of the server is in the state held. Another program's save is seen at the next tick,
    as a live page saw it before. All the queries of one handler now see one state (promise 8).
  - The -wal is moved into the database and begun again as before for the server's own saves, with
    nothing held. Another program's checkpoint waits for at most a tick, and one that does not
    wait mostly fails on a busy server: give it a timeout (`.timeout 5000` in the `sqlite3` tool).
    Beside another program that writes without pause the -wal grows further than it did.
  - A hold that SQLite refuses leaves each query to read by itself. No statement that writes starts
    while held: checked at each statement in the simulations and fuzzers, which run with a read
    held from each tick on. It found one write of the framework's own that had to let go first
    (the end of a worker's holds on packed files).
  - `docs/internal/decision-reads-hold.md` has the rule, its ends and what was not done.

- [#234](https://github.com/hireAlanAyala/kissly/pull/234)

  The TypeScript SDK's native code keeps no hand-off of its own: it calls the core, the one
  copy in Zig that every sidecar links (`packages/core/sidecar_core.h`). Handlers, and the
  JavaScript above the native code, are as they were.

  - `packages/ts/native/shm.c` checks JavaScript's arguments, makes one call of the core and
    says its status as a value or a throw. `shm_handoff.h`, the hand-off in C, is gone, with
    its four test programs and the `native` check of `handoff_checks.sh`.
  - `zig build native-addon` compiles the core for each Linux target and links it into the
    file Node loads, so that file is made from this tree's source wherever it is made.
  - At open the native code is told the protocol number and frame size its JavaScript was
    generated for, and refuses another's in one sentence that names both.
  - Three things differ from the code before, each compared by name in `handoff-compare`
    and held to its rule on both sides. Everything else is equal to the byte.
    - An answer that does not begin with the request id of its CALL is not written: the
      CALL is finished with nothing and the call throws. It used to be stored for the
      server to refuse. The visitor gets the same failure page, and the database is the
      same. A request's poll takes one CALL at a time, so no other CALL is held when it
      throws. The server ends the process, as it does for any answer that is not one, and
      starts another; the process says the cause on its standard error before the CALL
      is finished, since the server's own line says only that it finished with no answer.
    - Requests that wait together are run starting after the slot served last, round the
      region. They used to be run from slot 0 each time, so a waiting request no longer
      waits behind every lower slot. No document promised an order.
    - `workerHeld` throws for a run that is not the newest this process took in that
      slot. It used to answer from the slot's word for any slot and number. A worker host
      asks only about the run it was stopped in, and takes none after it.
  - The comparison leaves out what ends the process, and a request id of 0. On the core
    those are held by: a slot taken from a process that holds it, or given to it again,
    in `test-transfer` (`slot-given-again`, `slot-taken-away`, `slot-taken-away-unseen`,
    and the worker region's) and `src/project_tests_handoff.zig`; a CALL of request id 0,
    not run and finished with nothing, in `packages/ts/test/shm_poll_test.ts`.
  - What the C thread tests checked is checked on the core: races and a CALL run twice
    under ThreadSanitizer (`src/handoff_tsan_test.zig`), with two controls that must each be
    reported as a race; request areas that cannot be written (`RegionMap` in
    `src/dte/shm_process.zig`); the ordered loads and stores on ARM, counted per function
    (`handoff_checks.sh disasm`).
  - On a machine with one processor a process of requests gives the processor up after a
    poll that found nothing, and not after one that ran a request, as before: the core
    does not count the take that ends a round that ran something as an empty look.
    `one_processor_test.ts` counts it, in a region of two slots.
  - The native code takes bytes from a `Buffer` or a `Uint8Array` only (another typed
    array's length counts elements), and a handle is of one role: a poll on a worker
    region's, or a worker call on the request region's, throws.
  - The file Node loads takes `memcpy` and `memset` from the C library, as it did. With the
    core's stack probe came the compiler's support code and its own slow `memcpy`, which
    every copy of a CALL and an answer then used: the core in the addon is built without
    either. The file is 281 KB, not 472 KB, and exports 20 names, not 476. The core's look
    over the slots divides nothing.
  - An attack on this change planted 28 faults in the native code and the JavaScript
    above it. Seven were caught by no test that runs: each has one now, in
    `shm_poll_test.ts` and `worker_slot_test.ts` (what a handler was given and a query's
    answer are copies; what a poll counts; the number of each function name; a close or a
    poll from inside a poll; a collected handle gives its core back).

  Two versions of the native code under the TypeScript SDK can be given the same calls and
  compared to the byte: `zig build scripts -- handoff-compare --base=<commit>`. It is what a
  change to the hand-off must pass before it is merged.

  - From a seed, on one thread, `packages/ts/test/handoff_transcript.ts` plays the server on
    both regions for two processes: requests of every kind and size, cancelled, unreadable,
    run already and taken back; handlers that answer, throw and answer too long; a worker's
    queries in every right and wrong order, good and broken replies, stops at every point.
    After each step it writes what the call returned or threw, what the handler was given, and
    every slot's words with the hash of its answer.
  - The two files must be equal. The order in which one process runs requests that wait
    together is held to a rule for each side, at every step, and is not compared.
  - A run fails if a kind of step or an outcome it must see was never seen. `test-adapter`
    runs one on the tree by itself, so what the comparison covers cannot shrink unnoticed.
  - Shown on the code as it is: equal against itself for eight seeds of 20,000 steps, and
    twelve planted faults each caught (a changed byte, a cancelled request run, one run twice,
    a finish under a query, another query's reply taken, another process's slot finished).

  The native code of the TypeScript SDK is built for Linux only, on x64 and arm64. Kissly's
  server is a Linux program, and so are its handlers' processes; the two macOS builds of the
  file were never run with a server.

  - `kissly` built for a Mac stops at its build with one sentence, which names WSL 2 and a
    Linux virtual machine.
  - The SDK loaded on a machine it has no native code for says the same sentence.
  - `zig build native-addon` makes two files, not four. A project's server and the compiler
    that `kissly` downloads still name macOS as a target: they are not this file's.

- [#231](https://github.com/hireAlanAyala/kissly/pull/231)

  The core is now a library with a C header, which a sidecar in any language links
  (`libsidecar_core.a`, `packages/core/sidecar_core.h`, from `src/sidecar_core.zig`). Nothing
  uses it yet but its tests. The protocol, the memory's layout and TypeScript's side are
  unchanged.

  - `zig build test-transfer` runs the server's code against processes written in C over the
    header alone: 500,000 messages, every byte compared on both sides, in sizes from nothing to
    the largest. `test-transfer-full` sends five million; GitHub runs it on x86-64 and on ARM.
  - Then one fault at a time, each caught the way its scenario names: swapped answers, a
    ticket used twice, a torn copy, a length past the end, a skipped check, a lost wake, a
    child made by `fork`, a changed byte in either direction, a held slot given again or given
    away. The list is in `docs/internal/sidecar-protocol.md`, "The transfer test".
  - A ticket now names the core that gave it: no number is a ticket twice in a process. The
    ticket of a process's other region, or one kept across a server's restart, was accepted
    when its slot was held under the same number; it is refused and changes nothing.
  - A process may open a region by name and keep the server's socket itself
    (`sidecar_open_region`), close a core, and have several: never two for one region and
    process id.
  - The core keeps how much of a buffer an earlier request left (`sidecar_frame_open`); the
    adapter cannot get it wrong. A wrong argument from C is answered `INVALID`, and the
    library is always built with its checks.
  - A child made by `fork` that calls the core is stopped with a line. A take that finds a
    held slot given to another process stops the process there.
  - A request whose name's length was 65,525 or more, under a checksum that matched, stopped
    the Zig process with an overflow. It is refused as any request that cannot be read.
  - `sidecar_wait_arm` and `sidecar_wait_descriptor` let an adapter sleep in its own event
    loop. The server does not yet wake a process for a request: that is a later step.
  - The fuzzer of a sidecar's answers reaches a worker's stopped run in every run of 5,000
    events or more, and fails when it reaches none.

- [#230](https://github.com/hireAlanAyala/kissly/pull/230)

  The Zig code of a handlers' process is now the core that every sidecar will rest on
  (`src/dte/shm_process.zig`, `Core`). A process is given no address in the memory it shares
  with the server. The protocol, the memory's layout and TypeScript's side are unchanged.

  - A process takes a request as a copy in its own buffer, with a ticket, and hands its answer
    back from its own memory with the ticket. One function checks the ticket, copies the bytes
    and finishes, as one step under a lock of the slot. A worker's queries and result go the
    same way.
  - A handler that was given up on and writes late changes nothing, for requests and for
    workers: it writes its own memory, and its ticket is dead. The five tests that recorded the
    wrong result are turned round.
  - Every call in a wrong order has a status of its own and stores nothing: a ticket finished
    twice, a query while one stands, a finish under a query, an answer that names another
    request or is too long. The table is in `docs/internal/sidecar-protocol.md`, "The core's
    calls".
  - The checksum is made from the process's own bytes, so a stray write into the shared memory
    after the copy is refused by the server. It was made over the shared memory.
  - A take starts at the slot after the one it served last, lets in one thread at a time, and
    clears what an earlier request left in the buffer past the end of this one.
  - What a test stores that no core would is written by `src/dte/testing/process_fault.zig`.

- [#227](https://github.com/hireAlanAyala/kissly/pull/227)

  The guide says how to find which function of yours makes an action slow, with Node's profiler.

- [#239](https://github.com/hireAlanAyala/kissly/pull/239)

  The example shop charges a card once where a power cut could make it charge twice. A machine that
  loses its power can keep a retry of a payment and lose the server's record of it. The next start
  then ends the attempt before it again, and the shop took that old decline for the new attempt's.

  - The worker gives `payment_declined` the key of its attempt, and the action ignores a decline of
    another attempt than the order's. The order is `unknown` an hour later, and a person's retry
    sends the key that was charged.
  - The rule for a project of yours: an action that ends one of several attempts is told which, and
    compares it. The state of the row is not enough.

- [#228](https://github.com/hireAlanAyala/kissly/pull/228)

  The example shop finds an order whose charge was lost. A machine that loses its power can keep the
  order and lose the server's record of its worker. The order stayed `charging`, and could not be
  cancelled, completed or retried.

  - A cron, `mark_lost_charges`, marks it `unknown` an hour after the charge was asked for. It asks
    for no charge: a person's retry sends the same key.
  - Its test begins from kept rows, which have no worker: so a test can stand where a worker was
    lost (`tests/charge_lost.test`).

- [#225](https://github.com/hireAlanAyala/kissly/pull/225)

  The guide has an agent close each new status that no test reached (`level-growing.md`, step 4):
  a test, an `assert` where the code rules it out, or a word to the person why it stays.

  - `kissly check` is as it was: such a status is listed in `audit.txt` and fails nothing. Why it
    does not fail is in `docs/internal/decision-rejected-checks.md`.

- [#223](https://github.com/hireAlanAyala/kissly/pull/223)

  `audit.txt` says who reads each column: a `reads` line for each action and worker, beside
  `writes`.

  - It is SQLite's own word on each statement, so what a search for the column's name does not find
    is there too: `SELECT *`, a view, a trigger, a foreign key. The last three are named, as in
    `through view open_orders`.
  - A column that nothing reads has a line that says so. A query that only counts rows has a line
    for its table. An action written in Zig has a note that what it reads and writes is not listed.
  - The first `kissly check` after an update adds these lines to a project's list. None of them
    waits for a person, and `check` passes as before: read them in `git diff audit.txt`.

- [#222](https://github.com/hireAlanAyala/kissly/pull/222)

  The mistakes a new person makes first are said where they are, with the cure.

  - The build refuses a function that nothing defines in a page's script and in a `{{ }}` too
    (`client_function_unknown`), and not only in a handler such as `onclick`. It names the
    `action.x(...)` that was meant, and says when the function runs on the server.
  - The build refuses a signal that no page has (`client_signal_unknown`), and a `db.query`, which
    gives one row, used as a list (`query_used_as_list`): `db.queryAll` was meant. Where only the
    run can know, the failure names the same cure.
  - `genId()` in a page's handler was refused as a function that nothing defines. It is the
    engine's, and passes.
  - `kissly check` points at the character that is wrong in a test's data, and its help names the
    project's own actions and statuses. Where a test fails, `= printed:` shows what the handler
    printed.
  - `kissly dev` says a failure once: the handlers' processes and the server each said it. A
    worker that catches a failed query and goes on is said to, once, with the line that asked.

- [#220](https://github.com/hireAlanAyala/kissly/pull/220)

  The guide's page about one part of a page (`update-one-part.md`) has the part follow the
  database, where it asked every two seconds: a small action with `// live`, called once.

  - It says what to look out for, each tried first: the part's own address needs the page's check
    of who asks, a first call that fails is not made again, and a fifth tab has no place.
  - Its app, `examples/one-part`, has no timer. Its test uses five tabs, and stops and starts the
    server under open pages.

- [#218](https://github.com/hireAlanAyala/kissly/pull/218)

  `kissly dev` draws the pages that are open again after each save, and compiles nothing for a
  changed file of `assets/`.

  - Each open page becomes what a reload would show, about half a second after the save, and keeps
    what was typed, the focus and the scroll. It is asked for with one GET of its own address: no
    action is ever sent again. A new stylesheet is in place before the old one goes.
  - Page code that changed loads the page again when nothing was typed, and says that the page is
    out of date when something was.
  - A page opened while the handlers do not load is loaded by itself after the save that mends them,
    and once only: a page whose handler ends its process is not loaded for ever.
  - What was typed stays in its own field when fields are added before it, also in one with no id
    and in an element edited in place. Where no field is surely the same, nothing is drawn and the
    page says which field needs a name. An open dialog stays open.
  - A line added above a page's code compiles nothing and leaves open pages as they are.
  - One tab asks for the whole browser, so any number of open tabs hold one connection.
  - A built site holds none of it, neither in its engine's file nor in its server.

- [#219](https://github.com/hireAlanAyala/kissly/pull/219)

  The socket of the handlers' processes is in the data folder, beside the database, and its
  owner's alone: `site.db.sock`. It was `/tmp/framework_sidecar_<port>.sock`, a name any user of
  the machine could guess and take first.

  - It is private from the moment its name exists: the mode is set on the socket before it is
    bound (Linux), and read back; a socket that others can reach stops the start.
  - A `--data` whose path has more than 94 bytes is refused at the start, in words
    (`data_name_long`), when the server starts the handlers' processes: a socket's whole path
    has 107. A path counted from where the server is started is as good as a whole one.
  - The admin socket (`kissly trace`, `benchmark`, `dev`) is its owner's alone too. It stays in
    `/tmp`, named by the port, because its clients are given a port and no folder.
  - Two servers on one folder, a socket left by a killed server and a restart are as they were,
    each with a test.

  Before the sidecar's core is rewritten (`docs/plans/sidecar-core.md`, step 2), what today's
  hand-off holds has its tests, each seen to fail with its guard broken.

  - Through Node's real native code and the server's real bus (`project_tests_handoff.zig`): a
    handler given up on that goes on writing changes nobody's answer; a write into a finished
    answer is refused; no byte past a CALL's end reaches a handler after a longer one.
  - The Zig process code sums an answer where the handler can still write. That fault is on
    record as tests of what happens today (`shm_process.zig`, "today, a known fault"), both
    regions, and is mended in step 3.
  - Every end-to-end test fails when the real server's log has a line of the bridge that says
    an answer was not whole (`dte/testing/bridge_log.zig`).
  - Two answers swapped between two requests of one action are refused, and nothing is saved.
  - A sidecar's and a worker's start, stop, time limit and death are judged by the rows and the
    log afterwards, where they were judged by the answers.
  - CI runs the adapter's tests, the example's build and all of `test-project` on Node 26, the
    newest, beside 22, the oldest. Tidy fails a workflow that drops either.
  - Two tests met Node 26 saying something else than Node 22, and nothing of Kissly's wrong.
    A file that throws a value that is no Error gets three lines of Node's own above Kissly's
    error. `fs.rmSync` on a read-only folder fails with no `code`, so the test of a worker's
    sandbox removes with `unlinkSync`.

- [#217](https://github.com/hireAlanAyala/kissly/pull/217)

  Three faults TigerBeetle mended after we copied its files, mended here the same way.

  - A comparison that the pinned Zig compiler can compile wrongly, used on the failure record at
    every start, is written so that it cannot (`stdx.equal_bytes`).
  - A server started right after one was killed waits up to two seconds for the database's lock,
    not one: the system can hold a dead process's lock for a while.
  - The actions CI runs are named by commit, not by a tag that can be moved.

- [#216](https://github.com/hireAlanAyala/kissly/pull/216)

  The sidecar bridge's parts are measured apart, and tracked: the server publishing a CALL, a
  process taking it and answering, the server collecting the answer, and by themselves the
  checksum, the copies and the hand-off with next to no bytes; then the round trip between two
  processes (`src/bridge_benchmark.zig`, in `zig build bench`; `zig build bench-bridge` alone).

  - Node's half is measured the same way, through the real addon with a fixed page and no handler
    (`packages/ts/test/bridge_benchmark.ts`), so the bridge's cost and a language's are apart.
  - Every figure is a metric of devhub's batch, named `bridge_<side>_<part>_<size>`.
  - CI compares each part with the base commit's, both run in turn on one runner
    (`zig build scripts -- bridge-compare --base=<commit>`), and reports: over 1.10 of the base's
    processor time is said as slower; where the base differs from itself by over 3% there is no
    verdict. It refuses nothing there; `--refuse`, off, is for a quiet machine. Any commit that
    has the benchmark can be the base.
  - The instructions of a call's four parts are counted too (`bridge-count` under valgrind,
    `bridge_instructions_<size>`): the same on every machine, where time is not.

- [#213](https://github.com/hireAlanAyala/kissly/pull/213)

  A page of the guide: how a page asks again for one of its parts, with the actions there are
  (`update-one-part.md`, and its app, `examples/one-part`).

  - Under `kissly check` an open page is a page somebody sees. `document.hidden` was `true`, so
    code that rests in a hidden tab ran in no test.

- [#209](https://github.com/hireAlanAyala/kissly/pull/209)

  Two checks of `worker_run_test.ts` fail no more on a machine that stands still for a moment.
  They failed now and then, on changes that had nothing to do with them. Only the test changed.

- [#208](https://github.com/hireAlanAyala/kissly/pull/208)

  The build refuses two mistakes of a button that a browser passes over.

  - `onclik="..."`, a slip of an event that browsers have (`client_event_unknown`).
  - `onclick="svae()"`, a function that no signals script of the file has, no file of `assets/`
    names and no browser has (`client_function_unknown`).
  - What the build cannot be sure of is let through: a page that loads a script from outside
    `assets/`, a name that client code defines on `window`, an event a script may send.
    `window.name()` is never looked at.

- [#207](https://github.com/hireAlanAyala/kissly/pull/207)

  `kissly check` refuses a test whose ending is misspelt (`tests/book.tset`), and ends with 2. It
  passed over it in silence, and said that everything passed.

  - A whole test by another name (`book.txt`, `book.test.off`) is a note: it may be put aside.

- [#206](https://github.com/hireAlanAyala/kissly/pull/206)

  An address whose `:id` is no id names its action and shows the id, in the log and on the
  page under `dev`. `/book/abc` was told as an address no route takes, though `/book/:id` was
  there. A server users reach answers as before.

- [#205](https://github.com/hireAlanAyala/kissly/pull/205)

  A save that breaks a rule of a table names the `db.execute` it came from: `--> src/book.ts:18:5`.

  - The line is on the development page, in the server's log, and in `kissly failures`, `replay`
    and `check`. In an action with five saves there was only the SQL to look for.
  - So is it for a write the database cannot run, and one that changed another number of rows
    than `.expectRows` said. A full disk or another program's lock is no line's fault, and has
    none.
  - The same SQL twice in one `handle` is two lines, and both are said.
  - A request that succeeds pays nothing: the build leaves the list beside the handlers, and
    the server reads it after a write failed. A line added to a handler does not compile the
    server again.

- [#203](https://github.com/hireAlanAyala/kissly/pull/203)

  A test of `kissly check` says where a text stands and what an element is: `shows` and `hides`
  take a CSS selector.

  - `shows #booking "Cancelled"`: an element that matches says the text. `shows button:disabled`:
    one is there. `shows 3 #rooms li`: exactly three are. `hides #cancel`: none is.
    `shows "Cancelled"` alone is what it was.
  - The lines work on an open page, on a live page after the server told it, and on the answer
    to a request, by one rule of what matches. What a page hides never matches; `html`, `body`,
    the head and the choices of a list do. A style sheet is not seen.
  - An update is asked piece by piece, its ids letter for letter. A `hides` or a count whose
    selector asks what stands around an element (`#rooms li`, `li:first-child`) fails under
    one and says to open the page; so does a `shows` that no piece answers.
  - A `$name` in a selector is a value and never a part of the selector: `#$order` and
    `a[title="$name"]` match that value, whatever it holds. It stands in quotes, an id, a
    class or an attribute's value, and is refused anywhere else.
  - A `hides` of a selector that no test `shows` is refused before any test runs
    (`error[hides_unmatched]`), so a misspelt one cannot pass. With a text, some test must show
    that selector with that text.
  - What is no selector is refused before any test runs (`error[page_selector_refused]`), with
    its place. So is `[hidden]` of the element looked for, which can never match.
  - A failure says what was found instead: how many there were, what the element says, or the
    nearest element (``without `:disabled` it matches <button id="pay">Pay</button>``).
  - A test of requests alone that looks for an element is given the program that opens pages
    (jsdom, 23 MB, once). A project with no such line pays nothing.
  - `shows Lamp`, its quotes forgotten, is refused when read, as it was: an element's name
    that begins with a capital letter is a text without its quotes.
  - A selector the program of the pages does not answer (30 seconds, a page thousands deep,
    the program ended) fails its step, and the tests after it run.
  - On an open page, a press gives the button, link or field the focus (`shows #go:focus`),
    a seen child of an element with `visibility: hidden` is read, and a form's field named
    `children` or `value` no longer stands in for the form's own.
  - `kissly repl` refuses a step with such a line, in words, as it refuses `opens`.

- [#202](https://github.com/hireAlanAyala/kissly/pull/202)

  `kissly check` runs each worker's own code, against a service that fails. Until now a test
  only said how a worker ended, and nothing of ours ran what it does. No new word is written
  for it: a worker that a test ends is run with the id and data that test gave it.

  - The worker runs in a process with no network but a stand-in of ours. The kernel holds it
    there, on Linux: a name it looks up, an address it connects to, all of it comes to the
    stand-in. Of the environment `check` was run in it is given `PATH`, `HOME` and `TMPDIR`,
    so no key of yours reaches it, and a `.env` of the project is an empty file to it. Every
    file is read-only for it but a temporary folder that is gone after, and a process it
    starts ends with its run. What it asks the database is answered from the test's rows.
  - Time is the test's. While the worker only waits, its clock jumps to its next timer, so
    it is given its whole `// timeout` and nobody waits for it. Once `ctx.signal` is aborted
    the clock is the machine's.
  - The service fails in six ways, each tried twice, the second try in a new process, as
    after a restart: the connection cut, no answer, 500, 400, 402, and a 200 with nothing
    in it.
  - `check` fails for two things. A worker that is still running 5 seconds after its timeout
    passed, when the service never answers. And two tries of one job that send a different
    idempotency key in the same request. Both say the file, what was sent and what to do.
  - Everything else is written to `workers.txt`, beside `audit.txt`, to be read and
    committed: the queries, each request with its headers and body, how each of the six
    ended, and what two tries sent differently, as `<varies>`. A value that may be a secret
    is `<kept out>`: every header but a few plain ones, and a field named like a key, a
    token or a password. `git diff workers.txt` shows every later change.
  - A worker is run again when any file of the project, its data, or what its queries read
    has changed. With nothing changed `check` takes no longer than before.
  - https cannot be answered, so a worker that asks a fixed `https://` address, as a vendor's
    library does, is said to have asked it, and its six cases are not run. Reading or
    writing a file (`pack`, `unpack`) is refused in the same way, in words.
  - Where the machine does not let a program make a network of its own (some containers,
    Ubuntu 24.04 until a `sysctl` is set), `check` says so in one note, runs no worker, and
    the rest of it is as before.
  - Not yet: steps you write for a worker, saying where it may go, and letting a field
    through. Their words are to be decided (`docs/plans/worker-code-tests.md`).

- [#200](https://github.com/hireAlanAyala/kissly/pull/200)

  How a person will install Kissly: `curl -fsSL https://kissly.dev/install | sh`. The address
  works from the first release on.

  - The script looks whether Kissly runs on the machine before it downloads anything, and says
    in words when it does not: a Mac, Windows, Alpine, too old a Linux, a processor without the
    instructions Kissly is compiled for.
  - It checks what it downloaded, puts one program in `~/.local/bin` whole or not at all, and
    needs no `sudo`. It changes no other file: what to add to the PATH, and how to get Node.js,
    it says. Typed again, it updates.
  - A project built with another version of `kissly` is told which of the two is older, and
    the line that installs the version it names.
  - The guide says how to get `kissly`, have an older one, and remove it, and that a server
    needs none.
  - A release is two files, for x86-64 and 64-bit ARM Linux, and each is installed and used on
    a machine of its kind before it is made public. What the release script had for Windows,
    macOS, npm and Docker never ran, and is gone.
  - A failing test of a step that lets more than 64 runs of crons pass could say wrong counts
    of them, where some deleted a file. It says the right ones.

- [#201](https://github.com/hireAlanAyala/kissly/pull/201)

  A commit on a branch needs the quick gates only (`gates.sh --quick`): the slow ones run once,
  on GitHub, before a merge. The commit hook refuses such a commit on `main`.

- [#199](https://github.com/hireAlanAyala/kissly/pull/199)

  A trial runs no cron and no worker. A copy of the site charges no card and sends no mail,
  whatever keys it was given.

  - **Breaking:** a database put back with `kissly restore --as=trial` runs none of its crons
    and none of its workers. It did run them. To run one, name it at the start:
    `kissly start ... --run=send_code,close_carts`. The names hold for that start only, and
    there is no word for all of them: name each one that you have given a test key.
  - An action that asks for a worker that is not run is saved, as on the site. Its failure
    action is told at once: `ended: "no_answer"`, and `reason` says that the database is a
    trial. Nothing waits: a worker named at a later start runs what is asked from then on.
  - A cron that is not run does not count as failed and leaves no failure record.
  - `restore --as=trial` names the crons and workers that will not run, and every start of a
    trial says which run and which do not. A start that names a cron says that it runs now,
    on rows as old as the backup.
  - `--run` is refused, with what to write, for a name that is no cron or worker, a name
    twice, an empty name, and on a database that is not a trial. A site runs everything.
  - A database put back by a build before `--as` is taken for a trial, as before, and so
    runs none either. If it is the site, back it up and restore that with `--as=site`.
  - `kissly dev --run=<names>` gives the names to the server it starts. Development data runs
    everything, so there it is refused too.
  - Not held back: what a page's own script calls from the browser. And a trial given the
    site's `SECRET_KEY` takes every real person's cookie.

- [#198](https://github.com/hireAlanAyala/kissly/pull/198)

  `kissly check`, after eight agents attacked one app with it: large numbers no longer stop it,
  a test may pass 30 days in one step, and a button is found by its `aria-label` too.

  - A test that holds a number of 2^52 or more no longer stops `check` with an integer
    overflow. Its random requests are made from any number a test can hold.
  - One step may run 800,000 crons and workers, where it was 50,000: 30 days of a project whose
    three crons run every 10 seconds, in about two minutes. `kissly repl` has the same limit.
    A step past it is told to pass the time in several steps, and that no cron is at fault.
  - What `check` and `repl` keep of a step no longer grows with the runs in it. Runs that
    answered alike and wrote nothing are kept as one, with a count.
  - `clicks` and `types` find a control by its `aria-label` and by its visible text, where a
    button with a text was found by the text alone. Two that match are refused as before, and
    the refusal says what each is called, so buttons that all say "free" can be told apart.
  - `error[hides_unshown]` says what to write in each case: the text misspelt, a page of
    another test that shows it, or a text that only a mistake would put on a page. It says too
    that a run of one test by name reads the `shows` of all of them.
  - The guide's page about tests says, where it speaks of signing in, to write that once as a
    list of steps, and shows an id given to a list.

- [#197](https://github.com/hireAlanAyala/kissly/pull/197)

  `kissly restore` asks what the database is: the site, or a trial of it. Nothing chooses for you.

  - **Breaking:** `restore` needs `--as=site` or `--as=trial`. The old form is refused, and its
    error says what each means. Where you typed `kissly restore --data=<folder> <file>`, type
    `kissly restore --as=site --data=<folder> <file>` when this database is the site from now
    on, and `kissly restore --as=trial --data=<folder> <file>` for a copy to look at, in a
    folder of its own, while the site runs on.
  - **A trial never erases a file that its backup names**, nor one added before its restore,
    for as long as it lives. So a trial that was started with the site's bucket by mistake does
    not erase what the site had when the backup was made. A file the site adds later is not
    safe from it. What the trial adds is its own, and goes on the days of its start.
  - **The site erases deleted files on its days from its first start.** The wait of 7 days after
    a restore is gone. Only the files that unfinished workers were given are kept longer: the
    days of `--pack-delete-days` from that start, and for good where an application deletes
    none.
  - That is all the word changes. A trial's crons run and its actions start their workers, as a
    site's do: give a trial no keys of your payment or mail service.
  - The word is kept in the database: a backup of a trial is a trial's, until a restore says
    otherwise. Every start of a trial warns that it is one, and that it does not erase the files
    of before that are deleted on it.
  - A trial's backup that is put back as the site never erases what was deleted on the trial,
    of the files from before it. `restore` says that the backup is a trial's.
  - The restore's time is the newest file's that the backup names, when the machine's clock is
    behind it: a clock that is wrong at the restore loses no file.
  - Two restores into one folder at once: the second is refused (`restore_running`).
  - A copy put in place by hand (`cp`), not by `restore`, is taken for the site, as before, and
    with the site's bucket it erases the site's files. Only `restore` makes a copy safe.
  - A database that was put back before this version has no word. It is taken for a trial, so
    it erases no file older than its restore, and every start says so. To say which it is: stop
    it, `kissly backup`, then `kissly restore --as=site` (or `--as=trial`) from that backup.
  - Every error that names the command now names it whole. A restore that was stopped says the
    word of the copy that waits; given with the other word, the copy is told that one. Where an
    error cannot know the word it writes `--as=<site|trial>`, for you to put one of the two in.

- [#196](https://github.com/hireAlanAyala/kissly/pull/196)

  `kissly repl` plays the steps of a test one at a time, and prints what passed between the
  phases of each action. It is the first part of `repl`: there is no prompt yet.

  - `kissly repl empty < steps.txt` begins from the database the migrations make.
    `kissly repl tests/<name>.test < steps.txt` plays that test's steps first, then yours.
  - Under each step it prints the action and its status, the rows each query of its `prefetch`
    read, what `handle` returned, each write the action made, each worker asked for, the first
    line of the page, the workers that run, and what else ran, each with its own writes.
  - A write is a statement that ran, not a row that changed. A step whose writes changed no
    row says so.
  - What a step expects may be left out. With no `->` the answer is printed. An `expect` with
    no row under it prints its rows. What is written is held to the step as `check` holds it.
  - The lines that begin `->` or `given` are a test's: copied under their step, they hold.
    They are printed whole. Rows that an `expect` cannot hold are printed as `row`, with why.
  - When every step held, the last lines say what `kissly check` would still fail the steps
    for as a test: a worker's end with no `given`, a worker that still runs, and how many
    steps have no `->`.
  - The steps are played by the program that plays a test for `check`, on one server: a test's
    steps leave the same database, log and record in `repl` as in `check`, byte for byte.
    The same steps print the same lines every time.
  - It stops at the first line it cannot play. The end of a worker that nothing asked for is
    refused, and so is an end whose data is more than the server takes of a worker.
  - A pipe is read to its end before the project is locked and built, so a slow pipe holds up
    no `kissly check`. The note of a command that waits names `kissly repl` too.
  - `kissly check` fails a test whose worker ends with more than 4,096 bytes of data once its
    `$names` have their values, and says the size. It stopped with an internal error before.
  - `kissly check | head -1` and `kissly repl ... | head -1` end without an error when the
    reader has gone, with exit code 2.
  - `kissly check` fails a test in words when a row or a `let` holds an infinite number
    (`SELECT 1e999`, a sum past what a real holds). It stopped with an internal error before.
  - `kissly check` and `kissly repl` fail a step, and say why, when the records of what it ran
    could not all be kept, which a disk with no room left does. A step that expects nothing
    of its actions, one of the clock say, could pass before.
  - With standard output closed (`kissly check >&-`), what a command prints is no longer
    written into `framework/check.lock`.
  - Not built yet: a prompt (standard input must be a file or a pipe), steps on a page
    (`opens`, `clicks`, `types`, `sees`), going back a step, saving the steps as a test.
  - Exit code 0 when every step was played and all that was expected held, 1 when something
    did not hold, 2 when a line or the command was refused. `kissly repl --help`, and
    `framework/guide/testing-repl.md`.

- [#195](https://github.com/hireAlanAyala/kissly/pull/195)

  A fourth recipe, "Keep old promises": a rule changes after people have agreed to it. The row
  remembers its terms, one function decides from them, and both the old terms and the new are
  tested.

  - Its app has a test that begins from a booking kept before the change
    (`tests/kept/0001_january.sql`), so a page or a migration that gives an old booking the new
    terms fails `check`.

- [#194](https://github.com/hireAlanAyala/kissly/pull/194)

  You say how careful your agent should be. A new project's `AGENTS.md` has a level, and the agent
  asks you for it before it writes code.

  - **Sketch**, to try an idea: built fast, almost nothing tested. **Growing**, when real people use
    it: every rule written down, a test for each. **Serious**, when money or people depend on it:
    other agents read it and attack it too, five times at most. Until now every project was asked
    for the most.
  - The level is one word near the top of `AGENTS.md`, and you can change it at any time. `kissly
    new` leaves it `not chosen` and says so. With nobody to ask, the agent works as Growing and
    says that first.
  - Money and signing in get more care at every level.
  - Five new pages in `framework/guide/`: `level-choosing.md`, `level-floor.md` (money and signing
    in), `level-growing.md`, `level-serious.md`, and `level-going-up.md`, for code that was built
    with less care than you now ask. `AGENTS.md` is shorter: the steps of the higher levels are in
    their pages.
  - A project you have keeps its own `AGENTS.md`, which asks for no level. To have one, take a new
    project's.

- [#193](https://github.com/hireAlanAyala/kissly/pull/193)

  The guide says how to write your side of a service that fails, answers late or never answers.

  - `framework/guide/outside-services.md`, a new page: what the row says, what the person is told
    and the lines of a test, for a no, a failure, an answer that comes too late, an answer that
    never comes, a second charge or mail while the first is going, and a mail that was sent too
    late to be of use.
  - `framework/guide/workers.md`: its example told every answer but `succeeded` as declined. Now one
    action, `payment_answered`, reads the answer, and one that nobody thought of leaves the payment
    `unknown`. If you copied the example, look for its `else`.
  - `framework/guide/rules.md`: every value of a state gets its own line, and the end fails. A new
    project's `AGENTS.md` says it for `render` too, and names the new page.

- [#191](https://github.com/hireAlanAyala/kissly/pull/191)

  The framework is called Kissly. It was Tiger Web.

  - Breaking: the command is `kissly`, and a handler imports from `"kissly"` (it was
    `tiger-web`, and `"tigerweb-node"`). The variables of the build are `KISSLY_ZIG` and
    `KISSLY_CACHE`.
  - Breaking: a project's settings are in `.framework` (it was `.tigerweb`), and what a build
    writes in `framework/` (it was `tigerweb/`), with the server at `framework/bin/server`. Change
    them in your service's file, in `.gitignore` and in `package.json`:
    `"kissly": "file:framework/node"`.
  - Breaking: a site's database is `site.db` in its folder, and the framework's tables in it begin
    `framework_`. A folder made before is not read: make a new one with `create`.
  - Breaking: the cookie is `__Host-visit_id`, so everybody signs in again. What the
    engine serves begins `engine-`: packed files are under `/engine-pack/`, and a notice of a
    failure is `#engine-failure`. No route may begin `/engine-`.
  - None of the names on your disk is the product's now: another name of it would change the
    command and the import, and nothing of your data.

- [#190](https://github.com/hireAlanAyala/kissly/pull/190)

  Every error of the command line, of a start and of a failed request has one shape.

  - The name and what happened, then the place, what was saved, the cause in the system's or
    SQLite's own words, the rule behind it, and what to do. It is the build's shape:
    `error[port_in_use]: port 3000 is already in use`. A program that looked for `error: ` at the
    start of a line finds `error[` there now.
  - A refused start says whether anything was changed, on a line of its own.
  - A failed request is told in the same words by the log, the page `dev` shows, `failures` and
    `check`, and all 47 causes are listed in the guide (`failures.md`, "Every cause") with what to
    do about each. In the log it is one line, where a handler that threw had two: what looked for
    `given up:`, `sidecar failed:` or `worker failed:` looks for `error[` and the cause's name.
  - `failures --export` and `--export-text` into a folder that is not there say so, and the
    `mkdir` that makes it. They said `FileNotFound`.
  - When no answer came to a save, the page's notice says to look before doing it again.

- [#188](https://github.com/hireAlanAyala/kissly/pull/188)

  How much may be added in an hour is the owner's to say, and strangers cannot use up what
  signed-in people may add.

  - **Breaking, for a project that packs files:** its start is given three sizes, and is refused
    without them: `--pack-hour-site` (everyone together), `--pack-hour-person` (one visitor, or
    one signed-in person) and `--pack-hour-strangers` (everyone who is not signed in, together).
    Recommended, and what the refusal says: `--pack-hour-site=1GiB --pack-hour-person=256MiB
    --pack-hour-strangers=512MiB`, which are the two numbers that were fixed before, and half the
    site for strangers. Where nobody signs in, strangers get the same as the site. `dev` and
    `check` take the recommended ones. `create` prints them in the start command.
  - A signed-in person is counted by who they are: a new cookie gives them nothing more.
  - People who are not signed in share a part of the hour, of its bytes and of its files alike.
    They can fill it and refuse each other, never a signed-in person. A page is told
    `strangers_limit`, with words that say to sign in.
  - A stranger who is refused takes no place in the hour's count of visitors. Before, 8,200
    requests without a cookie used every place, and nobody could add a file until the hour ended.
  - Nothing changes in a handler, a page or `.framework`.
  - A start refuses a person's size under 16 MiB, strangers' under a person's or over the
    site's, and a site's over 64 GiB.
  - `docs/guide/files.md`, "How much may be added in an hour".

- [#188](https://github.com/hireAlanAyala/kissly/pull/188)

  An action deletes a file: `pack.delete(name, {})`.

  - In a handle, with its writes or not at all: `pack.delete(contract.file, {})` beside the
    `DELETE` of the row. `pack` is imported from `kissly`. At most 16 in one handle.
  - The name must be the whole of a column of a row that the action's `prefetch` read. What the
    request sent is refused (`pack_not_deleted`): anybody can send a name. So is a handle that
    deletes and writes nothing, and one that saves the name it deletes.
  - From the commit on the file is shown no more: `page.pack` fails and a public file's address
    leads nowhere. Its name is never kept again: a save that names it is refused
    (`pack_deleted`).
  - **Breaking, for a project that deletes:** its start is told how long the bytes stay in the
    bucket, `--pack-delete-days=<n>`, at least the age of the oldest backup you would put back.
    Without it the start is refused. `dev` and `check` need none.
  - **Changed:** a file whose name stands only in a worker's data is no longer kept for good. It
    is held while that worker runs, and let go when the worker has ended and no row named it.
    A worker that makes a file for a row still has its action save the name, as before.
  - **After `restore`, for 7 days, a database erases no file that was added before it:** not a
    deleted one, at any `--pack-delete-days`, and not one that an unfinished worker was given.
    The database that was replaced may name it still, and so may the site, when the copy is a
    trial that was started with the site's bucket by mistake. After the 7 days they are erased
    when they are due. `restore` and every start in those days say it. A trial must have a
    bucket of its own: `docs/guide/build-dev-deploy.md`, "Backups". No new flag.
  - `check` fails a test that leaves a row naming a deleted file, or a kept file that no row
    names, and says both ways out: name it in a row to keep it, or delete it.
  - `check`'s random requests no longer report a mistake that no application has: late in a long
    run, a worker could be made to give the id of a row where it gives a file it made.
  - Protocol 31 (a handle's answer carries the names), log format 8 (an entry records them).
    The Rust SDK has no `pack.delete` yet.
  - Keep by default: `docs/guide/files.md`, "Deleting a file".

- [#188](https://github.com/hireAlanAyala/kissly/pull/188)

  A handle is told which fields of its data are files: `ctx.packs`.

  - `ctx.packs.photo` is `{ name, size, kind, public }` when the data's `photo` is the name of a
    file this server gave out, and is not there otherwise. Save `ctx.packs.photo.name`; the check
    of the name by a regular expression is no longer needed.
  - Breaking: a file is a field of a call's data, and a call has at most 8. `pack(...)` inside a
    list or an object of the data is refused where the page calls, as is a ninth file. Give
    several files numbered fields (`photo_0`, `photo_1`) and read them as
    `Object.values(ctx.packs)`. A call with five to eight files was refused before and is taken.
  - A worker's `action` is held the same way for the files its run packed.
  - A CALL written as text has a `packs` field when its data has files. Sidecar protocol 30.

- [#189](https://github.com/hireAlanAyala/kissly/pull/189)

  The guide has a first page that is enough for a first feature, and shorter pages behind it.

  - `framework/guide/start.md`: a table, an action, a page and a test, in under 1,200 words. Its
    last table names every other page, when to open it and how long it is. `AGENTS.md`, `new` and
    `--help` point at it.
  - It shows the recommended way for a page to show a change: the action's own `render` sends back
    the piece it changed. `// live` is for changes that other people make.
  - A new project follows it: its page is not live, and `create_item`'s own `render` sends back
    the list. `your-first-app.md` makes the page live where people watch each other's votes.
  - `actions.md` and `time.md` take the place of `prefetch.md` and `an-application-in-parts.md`,
    `rules.md` and `changing-a-live-site.md` of `where-a-rule-goes.md`. `what-is-taken-care-of.md`
    is gone. `workers.md` is 1,200 words, and was 7,400.
  - `changing-a-live-site.md` answers in one place what an update does to rows, open pages and the
    start. The build's errors about tables name it.
  - A project you have keeps its own `AGENTS.md`: compare it with a new project's.

- [#187](https://github.com/hireAlanAyala/kissly/pull/187)

  A site on a server with one processor core is about twenty times faster.

  - The server and your handlers are two processes, and on one core each kept the other waiting.
    Now the one with nothing to do lets the other run. On one core of a rented server, nine pages
    to one save, 657 requests a second became 13,400; saves alone, 165 became 8,500. A page at
    a quiet moment takes 0.2 ms where it took 6.
  - There is nothing to set. The server looks at its start how many cores it may use, and says so
    in its log when it is one.
  - Two cores are still more than twice as fast as one, and nothing changed there. Nor for a
    container given a share of the time of several (Docker's `--cpus=1`): it was not slowed.
  - A server whose cores are changed while it runs notices at its next start.

- [#187](https://github.com/hireAlanAyala/kissly/pull/187)

  `reset` deletes development data only, and asks the database what it is.

  - `kissly schema reset` is `kissly reset`. It takes no `--data`: it works on the project's
    own data, and the old line is refused with the new one.
  - A database says how it was made, in a table of the server's own (`framework_data`): `dev` and
    `start --development` make a development's, `create` makes a site's. `reset` refuses a site's,
    whatever folder `.framework` names. There is no `--force`.
  - `restore` leaves a site's, whatever the backup was of. A `start` without `--development` on a
    development's makes it a site's, once, and says so.
  - A database made before this says nothing. It goes on starting; a reset of it is refused, and
    its files are deleted by hand, once.
  - A reset holds the server's lock while it deletes, deletes only files whose names are the
    server's, and prints the full path of each. One that was stopped is finished by `reset`; a
    server does not start on what it left. An emptied database file is no longer taken for one.
  - A machine that loses its power during a reset leaves the same: a whole database that a second
    `reset` ends, or none of it. Files people had added could come back before this.
  - `dev`, making a new database where the last one was deleted by hand, has what was left of it
    gone from the disk first. A power cut could leave its rows beside the new one.
  - `dev` on a site's data warns at its start: it applies each migration when the file is saved,
    and keeps what people send, so work on a copy.

- [#187](https://github.com/hireAlanAyala/kissly/pull/187)

  The command line says what to type, and less about itself.

  - `kissly create <folder>` is `kissly create --data=<folder>`, as everywhere else.
  - `kissly build --check` is `kissly build --locked`. When it fails it names the actions that
    have no number, and the file to commit.
  - `kissly trace --max=<size> :<port>` is `kissly trace --port=<n> --seconds=<n>`. Both are
    always given; Ctrl-C still ends it earlier, and `--file-max=<size>` bounds its file.
  - Each old line is refused with the new one.
  - `benchmark` is no longer a command: it loaded our own shop, and no other application.
  - `kissly` alone, or with `--help`, says every command, how it is typed, and which run on the
    site's machine. The server a project builds says its own in the same words. Each
    `<command> --help` has an example and what its exit codes mean.
  - A command or flag that is nearly right is answered with the right one, `--port 3000` with
    `--port=3000`, and all that is missing is said at once.
  - `kissly failures | head` is no error, and the list has a heading.
  - `start` says `listening on 127.0.0.1:3000` at every `--log`. With `--log=warn` it said nothing,
    and a deployment that waited for the line waited in vain.
  - `start`, `dev`, `build` and `new` say what they made and where, and no more; what a server says
    of its own parts is in `--log=debug`. `dev` says `rebuilt` after a save.

- [#186](https://github.com/hireAlanAyala/kissly/pull/186)

  `audit.txt` says how each query finds its rows.

  - A `query` line for each query in the code, tested or not: `finds by orders.id`, `reads all of
    orders`, `sorts for ORDER BY`. It names the action and what the code calls the answer. What a
    trigger or a foreign key of a write reads is said too.
  - An index dropped shows in `git diff audit.txt`. It is a fact and never a failure.
  - The same on every machine: SQLite plans each query on the tables of `schema.sql`, with no rows
    and no ANALYZE. Where the plan hangs on a value (`LIKE ?1`, an index `WHERE state = 'open'`),
    or on which of two indexes was made last, the line says `NOT KNOWN` and why.
  - The next `check` adds the lines. None of them waits for you to accept it.

- [#186](https://github.com/hireAlanAyala/kissly/pull/186)

  A test can begin from rows kept from before a rule changed.

  - `from kept/0001_january.sql`, the line under a test's name, begins the test with the rows of
    `tests/kept/0001_january.sql`: `INSERT`s of written values, as the tables were after
    migration 0001. The next line is an `at`. `check` makes the tables up to that migration,
    puts the rows in and runs every later migration on them, as a server does on a real
    database. A migration that gives an old row the wrong value fails the test; one that does
    not run on the rows fails it at the `from` line, in SQLite's words.
  - `kissly check --keep=tests/kept/0001_january.sql tests/ann_books.test` writes the file
    from the rows that one test left, numbered by the newest migration. It writes no file over
    one that is there, none while a worker still runs, and none of no rows.
  - A kept file is refused whole, with its line, when it holds anything but such an `INSERT`: a
    function, a parameter, a `SELECT`, a column left out whose default is the clock or a random
    number, or a row the tables of that day refuse. No test that begins from it runs.
  - `audit.txt` says `reached from kept rows by old_terms.test` of a rule that only such tests
    reach.
  - The guide's new page, "Test a rule that changed, on rows from before", also names in one
    place what to use when a `.test` is not the tool.
  - Not yet: the requests `check` makes up begin from nothing, never from kept rows.

- [#186](https://github.com/hireAlanAyala/kissly/pull/186)

  A test says what each worker was told, a misspelt `hides` is refused, and `check` runs the tests
  of your functions too.

  - Breaking: every step that says how a worker ended has a `given` under it, `ends threw` and the
    others too. Without one, a payment for the wrong amount passed. `check` fails and shows the
    lines to add, with what each worker was really told. Read each amount against your rule before
    you paste it. A worker that was told nothing has `given {}`.
  - Breaking: `hides "Cancled"` is refused when no test of the project `shows` that text: a
    misspelt one passed whatever the page said. A longer text that holds it counts. Every file of
    `tests/` is read for this, also when you name one test.
  - `unit_tests = <command>` in `.framework` is the command that tests your functions. `check` runs
    it after the written tests, whatever came of them, and fails when either fails. It has 5
    minutes. The last lines say how many tests ran, that none was found, or that no command is
    named. `check tests/<name>.test` does not run it, and says so.
  - A new project has that line, for tests beside their functions: `src/money.test.ts`. Add it to
    a project you have: `unit_tests = node --import tsx --test --test-reporter=spec
    "src/**/*.test.ts"`, on one line.
  - A test `check` finds by itself has every `given`.

- [#185](https://github.com/hireAlanAyala/kissly/pull/185)

  An update is safe to try, and loses no answer.

  - A start applies migrations last, once your handlers have loaded. A new version that does not
    start has changed no table: point the link back at the old one. Before, a version whose
    handlers threw left the tables changed, and only a restore led back.
  - Of two new migrations, the first still stays when the second fails. Ship a risky one alone.
  - At SIGTERM the server takes no new caller, answers the requests it holds, for at most 5
    seconds, and stops. A second SIGTERM, or Ctrl-C, stops it at once. A live page is ended, and
    its browser opens it again on the next server.
  - Nothing that is saved depends on the stop: a kill is as safe as before.
  - The scaffold's Dockerfile no longer stops the server with SIGKILL. In a project you have,
    take the `STOPSIGNAL SIGKILL` line out, and give `docker stop` more than 5 seconds.
  - Why: `docs/internal/decision-start-order.md` and `docs/internal/decision-stop.md`.

- [#185](https://github.com/hireAlanAyala/kissly/pull/185)

  Kissly on a machine that has never seen it.

  - A build asks for free memory and swap first. Where compiling is sure to fail it stops, and
    says how to add swap; where it may, it warns. A machine with 1 GB and no swap used to hang.
  - The first build says that it takes 1 to 7 minutes. Unpacking the compiler takes 66 MB of
    memory, and took 750.
  - A deployed server logs why your handlers did not start at the first failure, and not after
    30 seconds. Handlers that hang as they load are named after 5. A Node that is missing or too
    old is refused at once, with its version.
  - `kissly --version` works, and the server's log says the release.
  - The program, and the server it builds, hold no folder of the machine they were built on. A
    crash still names files and lines.
  - `check` in a project with no tests says so without compiling.
  - `restore` says what to type for a backup its user may not read, and how much room the data it
    replaced takes.
  - A new project's `package.json` has a name, so a clone's install leaves the lockfile alone.
  - The guide: the `PATH`, Node, Caddy from its makers and why, the firewall first, a restore on a
    new machine, and going back after a migration that failed.

- [#182](https://github.com/hireAlanAyala/kissly/pull/182)

  A visitor can no longer save another person's photo as their own.

  - Once an action has saved a file's name, a request may save that name again only when a row
    its `prefetch` read holds it, a public file's as the whole of a column. This was so for a
    private file an hour after its upload. It now holds for public files too, and from the
    first save on.
  - Breaking: an action that writes a saved name without reading its row is refused whole, with
    the cause `pack_not_read` (it was `pack_private`). Look at an action that can arrive twice,
    a form that sends a photo's name back, and an action that moves a file to another row: each
    reads the row that holds the name in its `prefetch`.
  - A public photo's address pasted into a longer text, such as a comment, is saved as text. The
    rule is for a value that is the name and nothing else.
  - A worker's action and a cron are not asked, as before.

- [#182](https://github.com/hireAlanAyala/kissly/pull/182)

  The checks of a pull request end sooner, and run what they ran.

  - The project tests run on three machines, `test` and `test-arm64` on two each, and coverage
    apart from the benchmarks. `-Dtest-project-part=2/3` runs one part of the project tests here.
  - The heavy checks are skipped for a change to the Markdown of `docs/plans/` and
    `docs/internal/` alone, as for `site/`.
  - The gates run each fuzzer as CI's coverage does, with its events and its fixed seed.
  - The message bus's fuzzer tried one connection a run, and half its runs ended within five
    steps. It now tries one after another, and fails when it did not reach what it is for.
  - For whoever works on Kissly; nothing changes for an application.

- [#182](https://github.com/hireAlanAyala/kissly/pull/182)

  A test presses the page's own buttons.

  - `ann opens /orders/$order` gives a person a page that stays open and runs its own script.
    `ann clicks "Try the payment again"`, `ann types "Lamp" in "Name"` and `ann sees` are what she
    does on it. Under a press, each `-> action status` is a request the page really sent;
    `-> nothing` is a press that sends none. `shows` and `hides` then read the open page.
  - A live page changes when another person writes, with no step asking: `bob sees`. It stays
    live while the test lets time pass, a day too.
  - A step on a page that fails shows the page, the requests the pages sent with what answered, and
    what the browser's script reported.
  - The page runs in node on jsdom 31.3.0, and not in a browser. `check` installs it into
    `framework/pages/` the first time it plays a test that opens a page (29 packages, 23 MB), from
    a lockfile with checksums, and runs no install script. It is no part of a server. A project
    with no such test gets none of it, and a test that opens no page, run by its name, needs none.
  - What jsdom does not have (sizes, `localStorage`, a canvas, a module script, `confirm()`, a
    file to choose) fails the step that uses it as "not tested here". A page that only has such a
    thing is tested.
  - A script that never ends fails its step after 30 seconds, and the tests after it are played.
  - Not built: playing the same tests in a real browser, and pressing every button of a page
    with nothing written. `docs/plans/page-tests.md` says what each waits for.
  - `gaps/page-script` is closed: `bash src/scripts/gaps.sh` finds it.
  - How to write them: `docs/guide/testing-pages.md`.

- [#182](https://github.com/hireAlanAyala/kissly/pull/182)

  The guide to `kissly check` is three short pages, and the tool says the rest itself.

  - `docs/guide/testing.md` was one page of 6,141 words. It is now the first test and one table
    of every step (1,262 words), `testing-workers-and-time.md` (798) and `testing-check.md`
    (798). The tutorial ends by writing its rule as a test, and seeing it fail.
  - `kissly check --help` says the order of a run, where each kind of line goes, the exit
    codes and the line for CI, and `reference-cli.md` shows each command's own help. The old
    help said notes are on standard error: the notes on tests are on standard output.
  - `audit.txt` explains four more of its words in its first lines: `NOT REACHED`, `NOT RUN`,
    `NOT SEEN` (with `NEVER ENTERED` and `NEVER LEFT`), and `writes` and `deletes`. A list
    written before is written again with them, and nothing waits for you.
  - `never reached  create_order total_too_large` now ends in what that is: "a refusal nobody
    has seen work, or one that cannot happen". Of an `ok`: "nobody has seen this action work".
  - `docs/guide/testing-errors.md` is new: every `error[...]` that `check` refuses a test for,
    with an example. `./zig/zig build check-errors` writes it: each example is a test of a small
    shop, read by the parser and held to that shop, so the page shows what `check` prints. A
    test fails when an example is not refused once for its kind, and `ci -- scan` when the page
    is stale.
  - The pages are held to the code (`docs_check.zig`, run by `tidy`): each row of the table is a
    step the parser takes, and each word and method of the format has a row; what a page shows
    `check` printing is a file a test compares; a page over its word budget is refused.

- [#182](https://github.com/hireAlanAyala/kissly/pull/182)

  A new project tells an agent how to work on it, and has the guide in it.

  - `kissly new` writes an `AGENTS.md`: which tool to use when, how to go from a rule to a tested
    feature, and how the code is written. It is yours from then on: no build changes it, or adds it
    to a project that has none.
  - Every project has the guide of the version it is built with, in `framework/guide/`. `new` writes
    it and each build brings it up to date; git leaves it out, and so does a new project's
    container image. An older project's image leaves it out with a line in `.dockerignore`:
    `framework/guide`.
  - The page of the protocol between the server and the processes that run your handlers has left
    the guide: it is for whoever writes a language's adapter, and is in the framework's source,
    `docs/internal/sidecar-protocol.md`.
  - What the build and `check` say names a page where your project has it.

- [#180](https://github.com/hireAlanAyala/kissly/pull/180)

  The build reads a regular expression as one.

  - A quote, a backtick, a brace or a slash in a regular expression no longer stops the build
    with "has no body here": `.replace(/`/g, "")` and `/[{"']/.test(name)` build.
  - Code after such a regular expression on its line is checked. A `Date.now()` there was not
    seen, and built.
  - A file that does not parse is refused with that one error, in a project with more than 64
    errors too.

- [#180](https://github.com/hireAlanAyala/kissly/pull/180)

  `kissly dev` says when a page shows an old value of the server's.

  - `sig back = ${value(order.back_cents)};` takes the server's value once, when the page is
    loaded. When an update of a live page brings another and the page shows the signal, the page
    and the terminal of `dev` name the signal, its file and line, and what to write instead.
  - It is silent for a signal that the page's code or an answer sets, that nothing on the page
    shows, or whose value is another at every render (a random one, the time).
  - Only in `dev`. A real site checks nothing and says nothing.

  A save under `dev` that changes only a page's markup is shown at once in the tabs that have a
  live page open. They showed the old page until something was written.

- [#180](https://github.com/hireAlanAyala/kissly/pull/180)

  A test can make a cron late, and `kissly check` makes them late by itself.

  - A written test keeps all crons together: two of every 30 seconds run in one instant, so
    what one cron ends and another tidies is tidied in the same second, and no step stands
    between. A server never has them so. The new step `end_overdue runs 20s late` makes that
    cron's next run come 20 seconds after it is due, once; its later runs count from that
    run, so it stays behind for the rest of the test. The other crons are not moved.
  - The time is one second at least, and at most the cron's interval or five minutes, the
    longer of the two: as late as a server's schedule makes a cron. A name that is no cron
    is refused with the project's crons, a line with no time or no `late` with what to
    write, a time past the most with the most.
  - In half of its 32 runs `check` makes each cron late by seconds of its own, now and then
    by up to five minutes, as after a run that failed. The other half is as it was. An
    action that trusts what another cron has written by now is found where an `assert` or a
    constraint says so, and is kept as a test that begins with its `runs late` lines.
    Counted on the shop with twelve faults planted, 40 seeds: 447 finds before, 445 now.
    Not found: such an action at the end of an hour's hold, in an application with many
    crons (`docs/plans/our-gaps.md`).
  - `gaps/cron-second` is closed: `bash src/scripts/gaps.sh` finds it.
  - A test in `framework/check/found/` that you changed and that cannot be read fails `check`,
    and its last line now says so: "nothing went wrong; 1 test in framework/check/found/
    refused, see above". It could read "nothing went wrong" alone.
  - The guide says that a written test keeps crons together, and that an action which
    looks for lost work must call it lost only after longer than the worker's timeout.

- [#180](https://github.com/hireAlanAyala/kissly/pull/180)

  A test `check` made that you have edited is yours: it is never deleted, nor written over.

  - A test in `framework/check/found/` with a slip of the hand in it was said to "no longer fit
    the project", and deleted. It is now refused as a test in `tests/` is, with the line that is
    wrong, and stays as you left it. `check` fails until it is mended, or you delete it.
  - One you edited whose mistake is then mended is not written over with the last answer.
  - `check` knows its own by a copy of what it wrote (`framework/check/found_written/`): a file
    that is not that copy, byte for byte, is yours. In doubt it is kept. One nobody touched is
    still filled in when it holds, and removed when its action is gone.

- [#180](https://github.com/hireAlanAyala/kissly/pull/180)

  `audit.txt` says `reached by`, not `tested by`.

  - A rule's line said `tested by` when a test had got there, which is all `check` knows. In
    an application with 22 mistakes that no test found, the action of 21 had every status
    "tested by" a test. The line now says `reached by`, and `NOT REACHED` where it said `NOT
    TESTED`: `grep "NOT REACHED" audit.txt`.
  - An `assert` that `ran in` many tests held in each: none of them met the case it refuses.
    The note at the top of the file and the guide say so.
  - Your committed `audit.txt` is written anew by the next `kissly check`. The diff is these
    words on every `rule` line and in the notes at the top, and the new lines of the entries
    below. No step is new by it and none is lost, so nothing waits to be accepted: commit the
    file.

- [#180](https://github.com/hireAlanAyala/kissly/pull/180)

  A test may end while a worker the clock asked for still runs.

  - A worker that a cron's run asked for while time passed, or the failure action of a worker
    that timed out then, no longer fails the test that ends before it does. Such tests ended in
    a wait counted by hand to the second between a timeout and the next cron, and a change of
    a retry time broke tests about something else. Those last lines can go.
  - A worker that a step of the test asked for must still be ended: by its request, or by the
    action that an end the test gave a worker ran. A request that asks for a worker it should
    not is found as before.
  - `audit.txt` names each worker that tests left running, and the tests: `left running ... at
    the end of ...`. Nothing of those runs is tested there.
  - The guide says what `ends timed out` does to the clock: it moves on by what was left of the
    worker's timeout, and what falls due in that time runs.

- [#180](https://github.com/hireAlanAyala/kissly/pull/180)

  `audit.txt` says no more than the tests saw.

  It is read for the rules no test would notice, and a line could be read as more than it knew.

  - A line ends `, once` when one step of all your tests got there: the rule has been seen with
    one set of values.
  - An `assert` is `ran in`, and no longer `tested by`: it held there, and no test can expect one
    to fail. One that never ran is `NOT RUN`.
  - `NOT TOLD APART` names a field of a worker's `given` whose value the worker's row held in
    more than one column, each time a test stated it. A half refund sent as the whole charge
    had passed every test: all of them refunded in full, so what was owed and what was paid
    were one number. The line names the two columns, and goes when a test states a `given`
    where they differ.
  - `ends` lines name each status, other than `ok` and without `keep: true`, of an action a
    worker names: nothing is saved, and the failure action does not run. The work ends in
    silence. They come from your code, tested or not.
  - While a new step or a lost line waits for you, `audit.txt` is written all the same, and
    says what your tests reach now. It said `NOT TESTED` of rules whose tests had just passed.
    The lines that wait are marked: `grep "NOT ACCEPTED" audit.txt` shows every one, where the
    message shows twenty. Accepting is still the `mv`.

  Your `audit.txt` changes once, in these words. No step is new by it and none is lost.
  (`tested by` and `NOT TESTED` in this entry are `reached by` and `NOT REACHED` since the
  entry above.)

- [#179](https://github.com/hireAlanAyala/kissly/pull/179)

  Files too large for a request: a photo, a contract (docs/guide/files.md).

  - A page sends one with `pack(input.files[0], { public: false })` in an action's data, and the
    action is given its name, which it saves in a row. When the file cannot be sent the action is
    not called.
  - It always says who may see the file, and the build refuses it otherwise. `{ public: true }` is
    for what anybody with the address may see: its name is its address. A `{ public: false }` file
    is shown by an action of yours, whose render answers with `page.pack(name, {})`.
  - A worker reads it with `await unpack(name, {})` and makes another with
    `await pack(bytes, { type: "image/jpeg", public: false })`, where it says who may see it too.
  - A file that no action saves within an hour is deleted.
  - `kissly dev` keeps files in a folder beside the database. A real site keeps them in a
    bucket: give `start` also `--pack=https://<endpoint>/<bucket>`, with `PACK_KEY_ID` and
    `PACK_SECRET` in the environment. It refuses to start without one when your project has files.
  - A project with no files is compiled without any of this.
  - A test adds a file with a step: `ann packs $photo jpg 48213 private`, or `public`, which is
    always said too. `kissly check` adds files in its own requests. `packs` can no longer be a
    person's name in a test.
  - An option after a command's other words, as in `kissly failures 3f9a0c51 --data=.`, is
    refused with what to write.

- [#179](https://github.com/hireAlanAyala/kissly/pull/179)

  `kissly check` says "Keep it as a test" only of a test that passes.

  - Once you mended what a test in `framework/check/found/` showed, `check` told you to keep it,
    and the test could fail in `tests/`: a worker it asked for still ran at its end, or a route
    refuses now what it sends. It is played as your own tests are first, and what it still needs
    is said, with the ways to write a worker's end. Which end is right is yours to say.

- [#178](https://github.com/hireAlanAyala/kissly/pull/178)

  Kissly's own gaps are cases that run. Each fault of ours that an experiment showed is a small
  application in `gaps/`, right and wrong, and `bash src/scripts/gaps.sh` says which of them
  `check` finds today. How a round finds, sorts and closes them: `docs/internal/gap-loop.md`.
  For whoever works on Kissly; nothing changes for an application.

- [#177](https://github.com/hireAlanAyala/kissly/pull/177)

  The guide answers what people met while building and mending a whole application.

  - Two new pages: forms, with every kind of field and a form for each row, and signing in with a
    code sent by email, with limits that a stranger cannot turn against the owner of an address.
  - Workers: a refusal by the action a worker names ends the dispatch, and no failure action runs;
    how to look a charge up without charging again; how to try for days, with growing pauses.
  - Crons: what comes free by the clock and is owed to somebody. Rules: an `assert` that lets
    `kissly check` notice a double booking, and a request sent twice that makes one row.
  - Live pages: a server's value in a signal goes stale.

- [#176](https://github.com/hireAlanAyala/kissly/pull/176)

  `kissly check` ends every worker in every way it can end.

  - A worker that one of its requests asks for is ended `threw`, `no answer` and `timed out`,
    whether a test of yours ends it so or not, and in each action it names that a test ends it
    with, with that test's data. Each ending is given first in two of the 32 runs at least, and
    a run gives a worker its endings in turn. Your failure action, and the actions a worker
    names, are tried on rows you did not think of.
  - A mistake in an action that a worker's end runs is found. It was passed over: a run left out
    an end whose action did not answer `ok`, and what that action had done wrong with it.
  - A worker is followed. While it runs, a run sends one to three requests about its row and
    then ends it: what is done to an order while its bank is asked is done before the bank
    answers. After it ended, a run sends requests about its row again, and a worker asked for
    again for the same id (a retry) is ended a second time: the same way first, then each
    other way.
  - A request is sent again where a repeat matters: straight after its answer (a button
    pressed twice), after the worker it asked for has ended, and after other requests wrote
    to its row (a delivery come late); now and then from another person, which stands in for
    the browser that never got its answer. A repeat that only saves twice is not reported:
    whether that is wrong is yours to say, with a constraint or an `assert`.
  - A run ends quietly. When it has sent its requests, every worker that still runs is ended,
    and time passes once so that each cron runs on what the ends left: no work is left to an
    answer nobody saw.
  - The server's error line for a failure action that did not commit (`dispatch held`) is
    printed as the found test is played, and no longer once for every random run that came
    to the same mistake.
  - When a process of the random runs ends before it says what it found, a line says how: the
    signal that ended it, or its exit code. The message guessed at memory.
  - The report names the ends no run gave, on `never ended` lines: an action a worker names that
    no test ends it with, and a worker none of the requests asked for.

- [#175](https://github.com/hireAlanAyala/kissly/pull/175)

  A project has one shape, and `kissly dev` alone starts it.

  - `dev` and `build` install the project's packages when they are missing or out of date. After
    `kissly new`, or a fresh clone, there is one command to type.
  - Breaking: `kissly start` runs your handlers itself. It took the command after `--`, the same
    line in every project; it takes none, and says so. Type now
    `kissly start --address=127.0.0.1 --port=3000 --data=/var/lib/shop`, in your service's file
    and in your Dockerfile's `CMD` too (there `--address=0.0.0.0`).
  - Breaking: `.framework` has no `build` and no `start` line, and names the version of `kissly`
    the project is built with. Delete the two lines and write `version = 0.1.0`. Another version
    refuses to build it.
  - Breaking: actions are in `src/`: `git mv handlers src`. `dev`, `build` and `check` take no
    folder: `kissly dev`.
  - Breaking: `operations.json` is at the project's root. `mv framework/operations.json .` in a
    project you have. Everything in `framework/` is generated: do not commit it
    (`git rm -r --cached framework`, and `/framework/` in `.gitignore`).
  - Breaking: `package.json` names the framework's package as `"kissly":
    "file:framework/node"`, a folder that `kissly` writes. `npm ci` no longer removes it.
  - Every command works from any folder inside the project.

- [#175](https://github.com/hireAlanAyala/kissly/pull/175)

  Every command knows the project's data, and each choice of a command is one flag.

  - `kissly failures`, `replay` and `schema reset` read the data of `.framework` when you name no
    folder: `kissly replay 3f9a0c51`. `--data=<folder>` names another.
  - Breaking: they take no folder as a plain word. It was `kissly failures . 3f9a0c51`;
    type `kissly failures 3f9a0c51`, or `--data=.` before the reference.
  - Breaking: `start --log=warn|info|debug|trace`. It was `--log-quiet`, `--log-debug`, and
    `--log-debug --log-trace`.
  - Breaking: `start --failures=failures|inputs|calls`. It was `--failures-inputs` and
    `--failures-calls`, and `--failures=<n>` was a count: that is `failures_max = <n>` in
    `.framework`, read at each start, so a change of it needs no build.
  - Breaking: a failure's page shows its record on a server started with `--development`, and on no
    other. `--failures-on-page` is gone; type `--development`, never on a server users reach.
  - Breaking: `benchmark` needs `--ops`, and loads only a server started with `--development`: it
    writes thousands of rows, and they stay.

- [#175](https://github.com/hireAlanAyala/kissly/pull/175)

  A call kept as text is a test.

  - `kissly failures --export-text=<file> <reference>` writes a recorded call as text, with what
    your handlers answered. `kissly replay <file>` compares: `same`, exit 0, or `different`, exit
    1, with what differs and whether your handlers changed since. Delete `answer` from the text to
    edit the call and look at the answer.
  - `kissly replay` builds first, so it runs your source as it is now. When the build refuses, it
    shows why and exits 2.
  - `kissly replay <folder>` runs every text in it, and exits 1 when any differs.
  - Breaking: `failures --export=<file>.json` writes a record, as any other name does.
    `--export-text` writes the text.
  - Breaking: `failures --raw` is gone. Type `--export-text=<file>`.
  - Breaking: a text of an older `kissly` (`"framework_call": 3`) is refused. Write it again from
    its record with `--export-text`.

- [#175](https://github.com/hireAlanAyala/kissly/pull/175)

  `ctx.call` says which call of which page an action is.

  - Breaking: it was `ctx.dispatch`, `{ page, order }` or null, in `route` (`req.call`) and in every
    phase. "Dispatch" is the word for starting a worker. The build refuses the old name and says the
    new one. The type is `CallOrder`, which was `DispatchOrder`, in the Rust crate too.
  - Breaking: a call kept as text has it as `call`, and its version is 5.

- [#175](https://github.com/hireAlanAyala/kissly/pull/175)

  A server says at its start what it does that you did not ask for.

  - Its first lines say what is logged, that nothing is traced, and which failures are kept, on how
    many MB of the disk and whether with what users sent. Each names the flag that changes it.
  - The guide has every default in one table, with what to use for a real site and why ("Which
    options to give", in on-the-internet.md).
  - `kissly dev --address=0.0.0.0` lets a phone or a container reach `dev`. Without it only your
    own machine does, and `dev` says so.

- [#175](https://github.com/hireAlanAyala/kissly/pull/175)

  `dev`, `check` and `replay` run beside each other.

  - A file you save is built while tests run: `check` plays a copy of the build to its end, whatever
    is saved meanwhile. `dev` could show the failure page until the next save.
  - `replay` runs a copy too. With `dev` building beside it, `replay --all` could run two versions
    of your handlers.
  - A second `check` waits for the first, and says so.

- [#175](https://github.com/hireAlanAyala/kissly/pull/175)

  The recipe "One source of truth" puts back two cards that were moved at once.

  - When both moves failed, one card stayed where the database does not have it. Each goes back to
    its place. If you copied the recipe, copy its `drop` again.

- [#175](https://github.com/hireAlanAyala/kissly/pull/175)

  The benchmark `route_match` measures how a request's route is found.

  - It tried every route and went on past the first match, which no request does. Do not compare its
    figures with those from before.

- [#174](https://github.com/hireAlanAyala/kissly/pull/174)

  Tests sign a person in with one line.

  - Steps that many tests begin with are written once, in `tests/sign_in.steps`, and a test plays
    them: `ann plays sign_in {"email": "ann@example.com"}`. In the list `they` is whoever plays it,
    and `$email` the value given. Only the person's cookie and the rows are left afterwards.
  - The steps are your real actions, as in a test, and each says what it answers. A step that fails
    in a list is shown with the line of the test that played it.
  - `audit.txt` says `tested by sign_in.steps` once for what a list reaches, and not each test.
  - `they` and `plays` are words of the format: a person of a test cannot be called either.
  - Play a list only for what the test is not about ("Steps that every test needs", in testing.md).

- [#174](https://github.com/hireAlanAyala/kissly/pull/174)

  One worker whose service is slow or silent no longer stops the others.

  - Each worker has 16 places of its own, where all of them shared 16. With a bank that did not
    answer, sixteen customers' payments refused every action that asked for any worker: nobody
    could be sent a sign-in code.
  - A worker leaves processes free for the others: its second run at once starts only if one is
    still free after it, and each after that only if two are. A payment that waits for ten minutes
    leaves two for the other workers' runs.
  - A worker that a named action asks for stays in the place of the worker before it, whatever its
    kind, so such an action is still never refused.
  - A refusal for room says which worker is full, what holds its places and what to do: in the log,
    in the failure record, on `dev`'s page and in a test's step. It said only that there was no
    room.
  - A run that waits for a slow service no longer uses a core while it waits. With one service
    silent, a machine with four cores answered 8,800 page reads a second; now 41,000.
  - A worker asked for after a second or more with none starts about 3 ms after the answer, where it
    took under 1 ms: a worker process with nothing to do looks for work less often.
  - Breaking: `start` runs 6 worker processes, not 4, each about 55 MB with nothing to do.
    `--workers` changes it.
  - Breaking: with `--workers=4` one worker alone runs 2 at once, where it ran 4; 6, the default,
    gives it 4. Under `dev`, which has 2 processes, a worker runs once at a time.
  - Breaking: in `kissly check` one worker alone runs at most 14 times at once. A test that ends
    a fifteenth before one of those is told that it waits to run.

- [#174](https://github.com/hireAlanAyala/kissly/pull/174)

  The guide says what people building a whole application had to find out.

  - A page shows how an application of some size is cut into actions, workers and crons, with one
    example followed from end to end ("An application in parts").
  - The guide says how to give staff and customers different rights, work in local time, refuse
    times that overlap, ask again for a charge whose answer never came, and move a project to a
    newer Kissly.
  - A new project takes imports that end in `.ts`, and type-checks its `tests` folder. In a project
    you have, set `noEmit` and `allowImportingTsExtensions` in `tsconfig.json`.
  - `kissly check` no longer notes names of one or two letters as one letter apart.

- [#174](https://github.com/hireAlanAyala/kissly/pull/174)

  A site's first start is safe, and what goes wrong in it is said once.

  - Breaking: `start` refuses to run without `--address=<ip>`, the address it listens on. Every
    start of a site must now give it, and until it does the server says how and does not run. Give
    `--address=127.0.0.1` with the proxy on the same machine, which we recommend; in a container
    `--address=0.0.0.0`, in your Dockerfile's `CMD` too; with the proxy on another machine, this
    machine's private address. It listened on every address, so a site was reached past its proxy,
    without https. `kissly dev` is now reached from its own machine only, not from a phone.
  - Breaking: `start` refuses to run without `SECRET_KEY`, and with the key that is in our source.
    It ran on that one with a warning, and anybody could sign in as anybody. Make a key once with
    `openssl rand -hex 16`, and give it to the server as `SECRET_KEY`, the same at every start.
    `kissly dev`, and a start with `--development`, need none. What is missing of the data
    folder, the address and the key is said in one go.
  - Whoever comes while a server starts is held until your handlers are ready, and gets the page.
    They got the failure page for about a second. Handlers that are not ready in 30 seconds end the
    start, with their own error as its last words; it went on, and every page failed.
  - `create` and `restore` say the whole command that runs the site. It was said without the part
    that runs your handlers, and every page failed.
  - A server started outside the project's folder, or without the framework's package in
    `node_modules`, says so and does not start. It ran, every page failed, and Node's own error
    came again at each retry.
  - `kissly trace` says which folder the server could not write in, as which user, and why. It
    said "Unexpected".

- [#173](https://github.com/hireAlanAyala/kissly/pull/173)

  A page's code knows whether its call was done.

  - Breaking: `await action.<name>(...)` rejects when the server says that nothing was changed: the
    handler threw, a rule of the table stopped the write, what was sent is too large, the page is
    out of date. It resolved, and a page that shows a change at once and clears its "saving" mark
    after the `await` then showed for good what the database does not have. A status of your own, a
    refusal too, resolves as before, and so does "saved, but the page could not be shown".
  - Breaking: the error is `NotConfirmed`, for no answer too. It was `NoReply`, and its `detail` is
    gone. It says one thing, `nothingChanged`: `true`, put back what the page showed; `false`,
    nobody knows, so put nothing back and send nothing again.
  - A call that gets no answer and that the page does not catch tells the visitor: "No answer came.
    It is not known whether this was saved." The page said nothing.
  - The guide says what a call that fails means for the page, and how to mark several saves at once
    ("When a call fails", in after-a-write.md). Clear such a mark in `finally`.
  - The help of `sql_too_long` says that a list is given as its JSON text.
  - "In use by another server" names that server on a busy machine too, where it sometimes did not.

- [#173](https://github.com/hireAlanAyala/kissly/pull/173)

  `kissly check` tries what you did not think of.

  - When all the tests pass, it sends 6,400 requests of its own to your handlers, made of what your
    tests send and of the rows there are: in other orders, twice, as someone else, with other
    amounts and longer lists. Nothing is declared for it, and the same code and tests give the same
    requests. It adds 4 seconds to the example shop's check.
  - An error thrown, an `assert` that did not hold, a write the database refused, a limit passed and
    a handler that ended its process are each shown with the shortest steps that bring them,
    written as a test in `framework/check/found/`. `mv` it to `tests/` to keep it.
  - It says which statuses nothing reached, and which actions no test sends.
  - Breaking: `check` exits with 1 when one of these requests goes wrong, and when a handler
    answers a call of your own tests otherwise when it is asked the same again: it keeps something
    in a variable from one request to the next.

- [#173](https://github.com/hireAlanAyala/kissly/pull/173)

  Rules of the handlers' syntax that were decided and not yet held to.

  - Breaking: every `db.queryAll` ends with `LIMIT` and a number written in the SQL, in a prefetch
    and in a worker, or the build refuses it. `LIMIT ?1` with `[50]` becomes `LIMIT 50` with `[]`.
    A list that is short for another reason says its number too.
  - Breaking: the address alone decides which action a request is for. Where two routes match one,
    fixed text wins over a parameter (`/items/new` over `/items/:name`), and the build refuses two
    of which neither wins. A `route` that returns `null` has refused the request: no other route is
    tried.
  - Breaking: handlers and workers run in American English (`en-US`), whatever the machine's
    language is, as they run in UTC. A page that relied on the machine's names its locale:
    `toLocaleString("de-DE")`.
  - Breaking: `ctx.id` is `null` when an action has no id, where it was 32 zeros. TypeScript says
    `string | null`: a function of yours that is given `ctx.id` takes both. The build refuses a
    `route` that writes an id of 32 zeros (leave `id` out), and an address with one matches no
    `:id`. In Rust it was an `Option` already.
  - A cron's `prefetch` may compute what it asks with, `[ctx.now - 86_400_000]`, and may make more
    than 4 queries, as a request's may. The build refused both.

- [#171](https://github.com/hireAlanAyala/kissly/pull/171)

  Two more recipes. "One source of truth": the server owns the data and draws the page, and the
  browser draws first only when a hand is on it. "Ask, don't trust": another service's message is a
  reason to ask it, never the answer, so a false one, a repeated one and a lost one do no harm.

  - An action with `// match DELETE` can be called from a page. The page sends its data as a body,
    as with every write, and the server closed the connection of a DELETE that had one, with no
    answer.
  - A page of its own says why a worker is kept small.

- [#168](https://github.com/hireAlanAyala/kissly/pull/168)

  A server that cannot save goes on answering pages, says what is wrong once, and saves again by
  itself.

  - With under 64 MB free on the disk a running server refuses saves, and takes them again at 128
    MB. A disk that was full stopped the server at each save.
  - While another program holds the database's lock, only the first save waits for it, one second.
    Every save did, and the whole site with it.
  - When the last save is more than an hour ahead of the clock, nothing is saved until the clock is
    set, or `start --clock-is-right=<today>` says that it is right. New saves took the wrong time
    of the last one, for as long as the clock was behind it. A clock that jumps ahead by more than
    an hour is said in the log.
  - What a worker's run ended with, and a cron's run, wait until saves are taken again. After two
    tries the worker's result was given up.
  - A database that may not be written, one that is damaged and one that is no database any more
    are causes of their own in the failure record. All were `database_fault`.

- [#167](https://github.com/hireAlanAyala/kissly/pull/167)

  An error says nothing false, and its reason is where the error is.

  - `schema reset` that cannot delete a file says first that the database is already emptied. It
    said only that a file could not be deleted.
  - `kissly dev` ends quietly when its server is stopped with it (a closed terminal, a service
    manager). It printed a stack trace of our own code.
  - A save that fails says which of six things stopped it: a rule of the table, SQL the database
    cannot run, another number of rows, a locked database, a full disk, a disk that fails. Every
    one had the advice about constraints and column types, and the cause `write_failed`.
  - A failed query, of a prefetch or a worker, has its reason in its own line and record. It was
    in the line before, which named no request. A worker's `db.query` throws with the reason; it
    said to look in the server's log.
  - A worker's failure action is given why the run failed: `ctx.data.reason`, what was thrown and
    at which line. It was given only `threw`, `no_answer` or `operation_failed`.
  - A `route` that ran and turned the request away is said in the log, by which of three it did:
    returned `null`, returned nothing, or returned an id that is not one. There was no line and no
    record, and `dev` had one text for all three. `dev` records them all. A deployed server records
    the second, a mistake; a visitor can send the other two without end, so there they are only
    logged: in a minute, the first of each action and a count of the rest. The browser is told what
    it was.
  - Asking for addresses that do not exist does not fill the log: in a minute, the first has its
    line and the rest are counted. There was a line for each.
  - Breaking: a `route` in TypeScript that returns `0`, `""` or `false` fails. It was read as
    `null`.
  - Breaking: protocol 28. A failure carries its place beside its text, `route_declined` says how
    and by which action, and a worker's query that did not run is answered with its reason. The
    write-ahead log is format 7; older logs are read.
  - Every line of the log about a request or a worker begins with its reference and names the
    action.

- [#161](https://github.com/hireAlanAyala/kissly/pull/161)

  The first recipe is "Chaining actions", and teaches what to do when a feature
  is too big for one action: save where the job is, and let the next step pick it up.

- [#162](https://github.com/hireAlanAyala/kissly/pull/162)

  `kissly check` writes down your application's rules, for the person who has to audit them.

  - When all the tests pass, `audit.txt` is written beside `schema.sql`, one fact on a line: each
    status, `assert` and constraint, and the tests that reached it or `NOT TESTED`; the actions that
    write each column; and, for a column whose `CHECK` lists its values, each step a row took from
    one to another, with its action and test. Commit it: `git diff audit.txt` is then what a change
    did to the rules. Nothing is declared for it.
  - Breaking: `check` exits with 1 when the tests take a step that a committed `audit.txt` does not
    have, or no longer reach something it says they reached. `mv framework/check/audit.txt
    audit.txt` accepts the new list.

- [#163](https://github.com/hireAlanAyala/kissly/pull/163)

  A site is backed up and put back with two commands, and a server whose files are taken away
  saves everything first.

  - `kissly backup --data=<folder> <file>` writes the database into one file, while the site runs
    or not. `kissly restore --data=<folder> <file>` puts one in its place: it keeps what was
    there, refuses a file that is damaged or from a newer version, and can be stopped at any step
    and given again. It says which workers had not finished in the backup, and runs none.
  - A running server whose database is deleted, moved or replaced stops within a hundredth of a
    second and writes every save into a new file first. It went on answering "saved", and all of it
    was lost. A start refuses until that file is restored, and says the command. Without room for
    the file the server stays, says why, and tries again.

- [#159](https://github.com/hireAlanAyala/kissly/pull/159)

  A running application never loses what it said was saved.

  - Fixed: messages and the guide told you to delete, move or copy files of the database, and doing
    so could lose saved rows. None does any more. A backup is made with SQLite, in a folder of its
    own, and a server is started on it there.
  - A start tells apart a disk that is full, a database another program has locked (and names the
    program), one it may not write, one that is damaged, a file that is no database, and a disk
    that failed. A full disk was said to be a damaged database.
  - Fixed: on a disk with too little room the failure record filled what was left. It is kept only
    when 64 MB stay free after it, and gives back what it took. A start needs 64 MB free.
  - Fixed: a failure record that a power cut left empty was moved aside, with its 130 MB.
  - Breaking: a site's data is a folder, made once. In place of `kissly start --db=app.db`, type
    `kissly create /var/lib/shop` once, and then `kissly start --data=/var/lib/shop`. In place
    of `schema --db=app.db reset`, `failures app.db` and `replay app.db`, type
    `schema --data=<folder> reset`, `failures <folder>` and `replay <folder>`. In `.framework`,
    `data = <folder>` takes the place of `db = <file>`. `dev` still makes its own database.
  - A start never makes a database, so a disk that is not mounted or a deleted file is refused and
    not served as a new, empty site. `create` and `start` refuse a folder inside the project, in
    memory, on a network file system, in a container's own files, or that this user may not write
    in, and database files that are another user's.
  - The files of a database can be read by its user alone.
  - One server runs on a database by whatever name it is reached: a link, a second mount and another
    container on the volume are refused as the plain name is, and the message names the server. A
    database's file with a second hard link is refused.

- [#158](https://github.com/hireAlanAyala/kissly/pull/158)

  Every SQL statement a TypeScript action runs is now one the build has checked.

  - Breaking: a prefetch and a handle may not give their `db` away. `load(db, ctx.id)`,
    `const d = db`, `{ db }`, `db["execute"]` and the like are refused at their line, and so is a
    second parameter that is not named `db`. The build reads the SQL where the function itself
    calls `db`, so in a function given `db` it saw nothing: a visitor's text pasted into SQL there
    ran, and so did a `REPLACE`. Have your function return values, and write the SQL in the
    prefetch or the handle. A function written inside the handle that calls `db.execute("...")`
    itself is read, as before.
  - A prefetch whose queries were all in such a function ran none of them, and the handle was given
    no rows, with nothing said. That is refused too, for the same reason.
  - A call written so that the build cannot find its SQL (`db?.execute(`, or `.execute(` on the next
    line) is refused. It ran unchecked.

- [#157](https://github.com/hireAlanAyala/kissly/pull/157)

  The docs have recipes: short answers with the whole code. The first shows that a worker is
  running. The guide on workers showed SQL joined with `+`, which the build refuses.

- [#156](https://github.com/hireAlanAyala/kissly/pull/156)

  The server's one thread no longer takes SQLite's lock at every call into it. A small write costs
  6% fewer instructions; measured over HTTP, about 1% more requests a second.

- [#155](https://github.com/hireAlanAyala/kissly/pull/155)

  What the tools say when something is wrong now leads to the place and the cure.

  - Fixed: `kissly schema --db=<file> reset` deleted any file it was given. It refuses one that
    is not an SQLite database, and one that is not there, and changes nothing. What it refuses goes
    to stderr.
  - What a handler or a worker throws is shown at the line of your own file, on the failure page, in
    the log, and by `failures`, `replay` and `check`. It was the line of a copy, or of the SDK. A
    `fetch` that fails says why, and an error in a page's script says the line of its handler file.
  - `kissly failures` shows the rows a handler was given.
  - A promise that fails and that nobody waits for is said to be your code's, with its line and the
    action it was started in, and `check` fails the test. `replay` stops a handler that does not
    answer in 10 seconds, unless a debugger holds it. The failure page says what to look for when a
    handler never answered and when its process ended.
  - `kissly <command> --help` prints the command's usage. A command, flag or folder that is
    mistyped is answered with the ones there are.
  - `kissly check tests/one.test` runs that test. A test that is refused no longer keeps the
    others from running; the exit code is 2 as before. `check` says which `.test.ts` files it leaves
    out. When a handler file cannot be loaded, `check` shows the error at its line.
  - `kissly start` and `dev` say what to do when the port is taken, the database's folder is not
    there, or the disk is full. `start` refuses a server that is older than the files beside it, as
    `dev` leaves it, instead of serving only failure pages.
  - `kissly build` says one mistake once, where it is, and what to write. A misspelt annotation
    or action name is shown the near one, a file that does not parse has one error, and what
    followed only from the first error is no longer said.
  - A status or an action may be named `error`, `test`, `return` or any other word Zig keeps. Text
    on a page that begins like SQL ("Delete it"), and fields and variables named `action` or
    `worker`, are no longer refused.
  - Fixed: inputs that made the build crash or never end: whole numbers past 64 bits, a table with
    an empty name, a folder that cannot be read, a migration that loops, a file nested very deep.
  - Breaking: a route that returns an `id` that is `undefined` (a parameter's name misspelt, a field
    the body did not have), `""`, `0`, `false` or `NaN` fails the request, and says so at its line.
    The action ran on id `000…0`, the same row for every such request, with nothing said. An action
    of no one record leaves `id` out, or returns null, as before; one that returned `id: ""` for it
    leaves it out. In a page's script, an action whose path has no `:id` refuses `undefined` as its
    id: write `null`.
  - Breaking: the build refuses a second SQL statement in one call. SQLite ran the first and passed
    over the rest in silence.
  - After "Build complete" the build says that it does not check types, and which command does.
- [#147](https://github.com/hireAlanAyala/kissly/pull/147)

  Fixed: the address that `kissly dev` prints when it is ready could come out in two pieces, with
  a line of your handlers' process between `http://localhost:` and the port.
- [#153](https://github.com/hireAlanAyala/kissly/pull/153)

  Fixed: with two projects on one machine, building one made the next build of the other compile
  its whole server again, though nothing in it had changed, and two builds at once ran one after
  the other. Each project now keeps its own compiled server, and they build side by side.
- [#150](https://github.com/hireAlanAyala/kissly/pull/150)

  A written test can say what a worker was told: `given {"amount": 3998, "key": "$order"}`, under
  the worker's end. Before, an action that charged for one hour and not for the four that were
  booked passed every test, because a test only said how the payment ended.

  - It is the whole of the data the action passed: a field too many, one missing or another value
    fails the step, which shows both. Without it a test runs as before.
  - Breaking: a person of a test can no longer be named `given`.
- [#149](https://github.com/hireAlanAyala/kissly/pull/149)

  `kissly trace` says where the time went, as text in the terminal. Before, its file could only
  be read in a browser's tool.

  - When a trace of a running server stops, it prints each kind of work (the stage and the action)
    with its count, total, median, p99 and longest, then the slowest single ones, and whether the
    trace reached its bound. `kissly trace <file>.json` prints the same for a trace made before.
    The file is as it was.
  - At its bound the command ends by itself. Before, it waited for Ctrl-C with nothing being traced.
  - Breaking: what `trace` says while it runs goes to stderr. Stdout holds the summary only.

- [#148](https://github.com/hireAlanAyala/kissly/pull/148)

  Fixed: a project stopped compiling as it grew, with an error from inside the framework that named
  no line of yours. It happened at 42 actions, and sooner in a project whose actions return many
  statuses or make many queries.

  - A project's size now has limits, far above what one person keeps in their head: 1,000 actions,
    256 workers, 1,000 statuses, 64 statuses of one action, 32 actions named by one worker. A
    project at all of them at once is built, started and asked on every commit.
  - What passes one is refused by `kissly build` at your line, with what to do about it. The
    limits are in `docs/guide/reference-limits.md`, with those of `kissly check`'s tests.
  - An action may return 64 statuses. The build crashed on the 17th.
  - A status or an action may have a name that is a word of Zig's (`error`, `resume`).
  - Refused at your line, where the compiler or the server's start said it before: a route with more
    than four parameters, path and query together, or a path over 256 characters; a worker's name
    over 64 characters; a query's name over 255; two queries of one prefetch under the same name;
    a cron that makes more than four queries.
  - An action may no longer be named `from_string`, `is_worker` or `is_mutation`. No project with
    one compiled.

- [#143](https://github.com/hireAlanAyala/kissly/pull/143)

  Every call you make of the TypeScript SDK takes the same arguments each time. None is optional:
  what there is nothing to say about is given empty. So there is one way to write each call, and the
  same one in every language to come.

  - Breaking: the parameters of `db.query`, `db.queryAll` and `db.execute` are one list, always
    there: `db.query(sql, [ctx.id])`, and `db.queryAll(sql, [])` with none. A list made before is
    spread into it, `[...ids]`.
  - Breaking: `page.html(markup, {})`, `page.run(code, {})`, `worker.<name>(id, {})` and
    `action.<name>(id, {})`, in a page's script too. The last argument could be left out before.
  - `kissly build` refuses each old call at its line and shows the call to write. One the build
    cannot read is refused when it is made.

- [#141](https://github.com/hireAlanAyala/kissly/pull/141)

  Fixed: a text value that begins with a byte order mark (U+FEFF) reached a TypeScript handler or
  worker without it. A handler that read such a value and wrote it back changed what was stored,
  with nothing said. `req.body` lost it the same way.

  - A request whose JSON body begins with a byte order mark is now refused by
    `JSON.parse(req.body)`. No browser sends one.
  - The server and a TypeScript sidecar check what they send each other in a quarter of the time:
    for a page of 130 KB, 261,000 cycles of the server instead of 1,042,000.
  - A browser's request headers take 11,900 instructions to read instead of 54,600. What is refused
    is as before.
  - What a handler answers is checked for control bytes in a twentieth of the work: for a page of
    130 KB, 110,000 instructions instead of 2,210,000. That was most of what such a page cost the
    server. What is refused, and the log's words for it, are as before.
  - Checking a visitor's cookie and making a request's random seed take half the work. Cookies and
    seeds are the same.

- [#139](https://github.com/hireAlanAyala/kissly/pull/139)

  Actions that write do less work: the server keeps the prepared statement of every write, as it
  did of reads. Before, SQLite prepared each `INSERT`, `UPDATE` and `DELETE` again at every run.

  - Two queries can no longer cost each other: reads were kept in 32 places, one text to a place,
    so two texts of one place were each prepared at every run. An action with four queries had a
    chance of 18% of holding such a pair, and nothing said so.
  - 256 statements are kept. Text made at run time (a value put into the SQL, not bound) takes the
    place of at most 16 of them, whatever number is made.
  - A statement with two or more `IN (...)` lists, those of the table's CHECKs among them, took its
    memory from the system again at every run. The server now keeps up to 4 MB of what SQLite
    frees (Linux with glibc). A large DISTINCT and a value of 100 KB gain as well.
  - Fixed: after a column was added to a table from outside the server, the first `SELECT *` of it
    had the old columns.
  - Requests a second of the example with 64 clients, before and now, on a rented 8-thread AMD
    machine (medians). The product page's difference is within what the same server differs from
    itself by:

    |                | before |    now |
    | -------------- | ------ | ------ |
    | accepted order |  5,050 | 11,080 |
    | refused order  | 19,290 | 25,960 |
    | stock transfer | 13,700 | 16,540 |
    | product page   | 40,850 | 41,900 |

- [#137](https://github.com/hireAlanAyala/kissly/pull/137)

  A whole number that JavaScript cannot hold exactly is refused, never rounded. Before, a handler or
  a worker that read 9007199254740993 from the database was given 9007199254740992, and nobody was
  told.

  - Breaking: a row with a whole number past 9007199254740991, either side of zero, fails the action
    or the worker's query, and the failure names the query, the column and the number. Read it as
    text, `CAST(total AS TEXT) AS total`; `BigInt(row.total)` is the number.
  - Breaking: a JavaScript number from 9007199254740992 to 2^63 given to `db.execute`, `db.query` or
    `db.queryAll` is refused at its line. Before, it was sent as a float, and a column of text or of
    no type lost its last digits. Give a bigint, which is stored exactly.
  - The Rust SDK reads and writes every 64-bit integer exactly, as before.

- [#135](https://github.com/hireAlanAyala/kissly/pull/135)

  `kissly check` plays your business rules as written tests: what each person does, and what they
  should see. Your own handlers run against a real database made from your migrations, in the
  simulated server, in seconds: 0.8 s for one test, 7 s for 100. A test says how a worker ends, and
  lets hours pass, without a card charged or a minute waited. A failure names the line, what
  happened instead, and the command that runs that call again. `docs/guide/testing.md` is the page
  to read.

  - The example shop's 23 rules are tests in `examples/ecommerce-ts/tests`.
  - `build`, `dev` and `check` find your actions in `src/` or `handlers/` without being told.

- [#131](https://github.com/hireAlanAyala/kissly/pull/131)

  Nobody can shut everyone else out by holding the server's 128 connections. Before, one person who
  opened 128 and left them open, or sent half a request on each, did: nothing ended a connection
  whose client was alive.

  - When all are taken and a new client waits, the connection idle longest, for a second at least,
    is closed for it. A request that is arriving or being answered, and a live page, never are.
  - A request has 20 seconds to arrive whole, from its first byte. A client that reads less than
    16 KiB of its answer in 30 seconds is cut off. A connection with no request on it is closed
    after 620 seconds: longer than Caddy, nginx and Google's load balancer keep one, so that a proxy
    never sends on a connection that is closing.
  - The metrics count them: `connections_ended_idle`, `connections_ended_room`,
    `connections_ended_request_late` and `connections_ended_send_slow`.

- [#132](https://github.com/hireAlanAyala/kissly/pull/132)

  Handlers, workers and the build hook are no longer given `SECRET_KEY`. Before, any package an
  application used could read the key the server signs logins with, and sign in as anyone.

  - Breaking: `process.env.SECRET_KEY` is `undefined` in your code, under `start`, `dev` and
    `replay`. If your application used it as a key of its own, give that key another name. Every
    other variable still arrives.
  - If you ran a package you do not trust, set a new `SECRET_KEY`. That signs everyone out.

- [#130](https://github.com/hireAlanAyala/kissly/pull/130)

  The example shop says what is wrong when what a person typed is refused: a message beside each
  field, and what was typed stays. Before, a name over the limit or an empty price was answered
  only "This could not be done", because the shop checked them in `route`, whose null says nothing.
  The guide shows how to write it: `docs/guide/where-a-rule-goes.md`.

  - In development, a request that every route declined is answered with the action's name and what
    a null from `route` means. Production's answer is unchanged.

- [#108](https://github.com/hireAlanAyala/kissly/pull/108)

  Actions that write commit in the order of their times, even when the machine's clock is set back
  and across a restart. `ctx.now` never goes back from one write to the next, and `ctx.now_us` is
  new: the same time to the microsecond, different for every write, for "newest" and "changed
  since".

  - `ctx.now` may be the same for two writes of one millisecond. Order rows by `now_us`.
  - A read's `now` is still the clock's, so after the clock was set back it can be earlier than a
    time a write recorded. Past 60 s the log says so once.
  - Fixed: one-trip writes (a prefetch the build can read) were not answered at all while other
    clients kept sending two-trip writes. With 32 clients of each: 0 a second before, 19,300 now.
  - Writes, and reads beside writes, are as fast as before to within 1%, with 64 clients at once and
    with one.
  - Slower: where some clients send only one-trip writes and others only two-trip writes, the
    two-trip ones. They were faster before because the one-trip writes were not answered, or were
    answered last. Requests a second, before and now:

    | 64 clients | two-trip writes | one-trip writes | reads |
    |---|---|---|---|
    | half and half, no reads | 58,900 and 19,300 | 0 and 19,300 | |
    | a third each | 33,000 and 11,100 | 3,300 and 11,100 | 38,400 and 54,500 |
    | 60% reads, 20% each write | 13,900 and 11,700 | 12,100 and 10,800 | 45,900 and 53,400 |
  - Breaking: sidecar protocol 27. A sidecar of protocol 26 is refused at READY; rebuild against
    this server.
  - Breaking: a CALL written as text by an older version (`failures --export=x.json`) is refused.
    Export it again.

- [#127](https://github.com/hireAlanAyala/kissly/pull/127)

  A request that is too large is answered. Before, a body over the project's `body_max`, or an
  address and headers over 8,192 bytes, had its connection closed with no answer: the person saw
  the browser's own error, and the log said only `invalid HTTP request`.

  - The person sees that nothing was changed, that what was sent is too large, and the limit: a page
    for a link or a form, the notice for a call of a page's script. The page arrives while the
    browser is still sending, up to 64 MiB or 30 seconds.
  - The log has one line, `request too large: ...`, with the limit and what sets it.
  - A malformed request is closed with no answer, as before.

- [#112](https://github.com/hireAlanAyala/kissly/pull/112)

  A server that panics or faults stops, within 5 seconds, on every machine. Before, on 64-bit ARM
  Linux, some panics wrote one line of their stack without end: the server kept its port and its
  database and answered nobody, and nothing started it again because it had not ended. On any
  machine the same happened when its standard error was a pipe nobody read.

  - The words of a crash have a new line, `stack:`, with the bare addresses, before the functions
    and lines.
  - The CLI and `wal-replay` stop the same way.

- [#111](https://github.com/hireAlanAyala/kissly/pull/111)

  Every failure says which kind it is, in every language: a throw, a failed `assert`, a limit the
  SDK refused at the call, or a CALL the SDK could not read. Under `kissly dev` an assertion
  stops the server, so that it is not missed, and a failure no longer costs a worker process.

  - A RESULT with the failure flag carries its class (`threw`, `assertion`, `limit`,
    `call_unreadable`) before its text, for a request's phase and for a worker's run. The failure
    record keeps it as the cause: `sidecar_failed` and `worker_failed` (a throw), and the new
    `sidecar_assertion`, `sidecar_limit` and `sidecar_call_unreadable`. `kissly failures`
    shows it as `class`, and reads each record by its own protocol: a record written before has
    no class, and says so.
  - Under `kissly dev` (`--failures-on-page`), an assertion stops the server once its record is
    written and its page sent; `dev` prints where it is and starts the server again at the next
    save. A worker's assertion stops it too. A server started any other way never stops for one.
  - A worker's run that fails, of any class, keeps its process: the process runs the next worker.
    Before, a run that threw had its process replaced, a start of 0.3 to 1.3 s for TypeScript. A
    run the server stopped, and one whose answer breaks the protocol, still have their process
    replaced. A request process already took its next CALL after any failure, and still does.
  - The TypeScript SDK marks each limit it refuses at the call (`writes_max`, `sql_max`,
    `page_max`, a worker's data, the randomness' bounds, ...) and its text names the limit;
    `assert` marks its own. A failure's text is cut on a character.
  - Breaking: sidecar protocol 26. A sidecar of protocol 25 is refused at READY; rebuild against
    this server. Failure records of protocol 25 are no longer replayed, and `failures` still
    reads them.

- [#107](https://github.com/hireAlanAyala/kissly/pull/107)

  The build holds a render to its handle's statuses both ways: a branch for each status the handle
  returns, and none for a status it does not. A misspelled or left-over branch stops the build,
  which names the status that was meant when one is near.

  - Breaking: a branch for a status the handle never returns is refused, `case "ok"` too, which
    the build asked for before. Remove it.
  - Breaking: only a test of `ctx.status` in the render itself counts. `const { status } = ctx`, or
    a test inside a function written in the render, no longer does: write `ctx.status`.
  - `storage_error`, a status nothing ever answered, is gone from every project's list.

- [#106](https://github.com/hireAlanAyala/kissly/pull/106)

  The SQL of a handler or a cron reads no clock and draws no randomness, as its code already did
  not. Before, `CURRENT_TIMESTAMP` or `random()` in a write gave other values when the same action
  was run again.

  - Breaking: such SQL fails its action and nothing is saved. Pass `ctx.now`, or a value drawn
    from `ctx.random`, as a parameter. The build refuses `CURRENT_TIMESTAMP`, `CURRENT_DATE`,
    `CURRENT_TIME`, `random()` and `randomblob()`; `'now'` in a date function is refused when it
    runs. In a Zig handler that stops the server.
  - Breaking: the build refuses a column in `schema.sql` whose `DEFAULT` is the time or random.
  - A worker's own SQL and a migration may still use both.

- [#105](https://github.com/hireAlanAyala/kissly/pull/105)

  An assertion is its condition alone and cannot be caught away; the SDK holds no helper of a
  shop's; handlers and workers run in UTC.

  - Breaking: `assert(condition: boolean)` takes no message, and only `true` or `false`. A failure
    names the file and line, and fails the phase or the worker's run even when the code catches it.
  - Breaking: `unreachable`, `price` and `shortId` are gone from `kissly`. Copy the ones you
    use.
  - Breaking for code that read the machine's time zone: it is UTC, whatever `TZ` says. Name another
    where you print a time.

- [#101](https://github.com/hireAlanAyala/kissly/pull/101)

  `kissly dev` says at once when it cannot work where it is run, and the guide says how to run
  Kissly on Windows (WSL 2) and on a Mac (a Linux virtual machine). Before, a project in a folder
  shared with the other system started and then did not see a saved file, and a machine without
  io_uring stopped only after the first compile.

  - `dev` refuses a project in a shared folder, WSL 1, a kernel with no io_uring, and io_uring
    turned off or blocked (Docker's default profile). Each refusal says what to do.

- [#97](https://github.com/hireAlanAyala/kissly/pull/97)

  Four mistakes that passed in silence stop, and say what they are.

  - Breaking: `undefined`, `NaN` or an object given to SQL, and `undefined` in what a worker, an
    action, `page.run` or `session` is given, throws at the line that gave it. Write `null` where
    empty is meant, and leave `session` out for no change. Before, SQL stored NULL.
  - Breaking: reading a column its query did not return, or a name its prefetch did not, throws
    and lists the names there are. Use `"name" in row` where one function reads rows of several
    queries.
  - The server reads back the settings its safety rests on, and refuses to start on a database
    that did not take one. A handler's SQL may run no `PRAGMA`: the build refuses it, and
    `SELECT ... FROM pragma_...`.
  - `zig build scripts -- seeds` runs the seeded tests from many seeds, every night on GitHub.

- [#92](https://github.com/hireAlanAyala/kissly/pull/92)

  Each worker slot in shared memory is held by the server or by one worker process, never both,
  as each request slot is (rule H, the hand-off). Before, a run's slot was told apart by
  sequence numbers: a stopped run's process said it was free with three stores, and if a query
  of the run was waiting the server could take the first of them as all three and give the
  slot to the next run while two were still to come.

  - A run is published under a fresh number and is the process's until it writes that number
    to `done`, its last store, with its result or with nothing, or until it is reaped. A stop
    stores `cancel` alone and takes nothing away; a run's queries take turns in its slot under
    numbers of the run's own (`turn`, `reply`).
  - A run that finished with no result of its own, or that handed a query over with none in
    the slot, fails at once, instead of at its deadline. A run stopped before its process took
    it is finished with nothing as it is taken, so the stop settles at once instead of waiting
    out the grace and a kill; as after any stop, that process is replaced before it runs
    another.
  - A run has one query in its slot at a time. The TypeScript worker host queues a run's
    queries, so queries started together (`Promise.all`) are answered one after another in the
    order they were asked, where before the second was written over the first and the run hung
    or failed. A run's function that returns while a query it did not wait for is still
    out finishes once that query is answered; queries it asked after that one are refused. The
    native addon refuses a query out of turn, a finish while a query is out, and any call on a
    run after it finished.
  - A run that finished just before its process's connection closed keeps its result; before,
    a close read first ended it as having no answer and ran its failure operation.
  - The TypeScript worker host reaches its slots only through the native addon, as the request
    loop does: one reader, in C, with the worker region's request areas mapped read-only.
  - Breaking: sidecar protocol 25. The worker region's slots are the request region's, six
    8-byte words and the frames' lengths and checksums in a block of 64 KiB. A worker process of
    protocol 24 is refused at READY; rebuild against this server. Failure records of protocol
    24 are no longer replayed.

- [#95](https://github.com/hireAlanAyala/kissly/pull/95)

  The build refuses a handler's SQL that does not fit the project's tables. Before, a misspelt
  column passed the build and failed every request that ran it.

  - Each statement is prepared by SQLite on the tables `schema.sql` makes, with the refusals the
    server has (`src/framework/authorizer.zig`). New errors: `sql_column_unknown`,
    `sql_table_unknown`, `sql_not_prepared`, and `sql_values_count` for a call that gives another
    number of values than its SQL has parameters.
  - Breaking for a project whose SQL never worked: SQL that always fails is an error of the build,
    also where the handler catches it.
  - `schema_object_differs` and `schema_rows_differ` show the first difference from both sides.

- [#91](https://github.com/hireAlanAyala/kissly/pull/91)

  A new project type-checks, says once why its handlers do not load, and installs with no
  advisory. Before, `npx tsc --noEmit` gave 14 errors inside the SDK, and one mistake at load was
  printed again at every start of every sidecar process.

  - A project made before this needs Node's types to type-check:
    `npm install -D @types/node@22.19.17`.
  - A sidecar that cannot start writes why in the file `FRAMEWORK_START_FAILURE` names. The server
    says it whole once, and in one line a minute while it goes on. Without the file it is printed
    at each start, as before.
  - tsx is 4.22.5, with esbuild 0.28.1.

- [#88](https://github.com/hireAlanAyala/kissly/pull/88)

  Each request slot in shared memory is held by the server or by one process, never both (rule
  H, the hand-off). Before, a slot whose CALL the server gave up (a stream's client gone) was
  given to the next CALL at once, while the process that took the first could still be writing
  its answer: the late answer stood where the next one was read, that answer was lost, and the
  process it went to was killed at the time limit though it had done nothing wrong.

  - Each CALL is published under a fresh number, and the slot returns to the server only once
    the process writes that number to `done` as its final store, or once the process is reaped.
    Giving a CALL up stores `cancel` and takes nothing away; the CALL's time limit runs on per
    slot, and new CALLs go to the process with the least in hand: the slots it holds and the
    requests between their round trips that will call it next.
  - A server started with `--sidecar` and no command, which sees no reap, has a quarantined slot
    back when its process finishes the CALL later.
  - An answer the process finished with that is not whole (no answer, a wrong CRC, another
    request's id) fails its request at once, instead of at the time limit.
  - The TypeScript sidecar maps request areas through a read-only descriptor, so they cannot be
    written, and handlers get their own copy of each CALL.
  - Breaking: sidecar protocol 24. The request region's slot header is six 8-byte words and the
    frames' lengths and checksums, in a block of 64 KiB, and the region's header is padded to
    one. A sidecar of protocol 23 is refused at READY; rebuild against this server. Failure
    records of protocol 23 are no longer replayed.

- [#89](https://github.com/hireAlanAyala/kissly/pull/89)

  **Breaking.** A project's tables change in numbered migrations (`migrations/0001_name.sql`),
  which a start applies, each in one transaction with its record of it, and foreign keys are
  enforced. Before, a change to `schema.sql` never reached a database that existed, and a
  `REFERENCES` was not checked.

  - A database made before this has no record of migrations and is refused, unchanged. Reset it
    once: `kissly schema --db=<path> reset` deletes every row, and the next start makes a new
    one. `schema apply` is gone.
  - The build refuses migrations that do not make what `schema.sql` makes. A start refuses a
    database that is newer, that was changed by hand, or whose rows break a foreign key.
  - A second server on one database is refused: a deploy stops the old one first.
  - The write-ahead log's format is 6. A server from before this does not read its entries.

- [#83](https://github.com/hireAlanAyala/kissly/pull/83)

  A request process that sends a frame on its socket after its READY is given up on. Before,
  the server read such a frame as the answer to the CALL it names, while that CALL was still out
  in its shared-memory slot to the process: an answer it refused crashed the server (an
  assertion of the slot's hold), and a two-trip request's first answer went on to a second CALL
  on a slot still taken (an assertion too). Any paired process could stop the server.

  - Its connection is ended and its kill asked, as for a worker process that does the same:
    its requests get the failure page, nothing applied, and their slots are held until it is
    reaped. The TypeScript SDK and the Zig sidecars send only READY on the socket.

- [#70](https://github.com/hireAlanAyala/kissly/pull/70)

  The shared memory a process held is given back only when that process is reaped. Before, a
  request slot whose process's socket closed, or whose kill was asked, was given to the next
  CALL at once, and a worker's run was freed at its process's close: a kill is a signal queued,
  not a death, and the old process could still read the new CALL and write the answer area.

  - A request slot or a worker's run whose process closed, or whose kill was asked, is held
    until the supervisor reaps that process. Every close asks the process's kill, so a process
    that closed its socket and runs on holds its slots no longer than its SIGKILL takes.
  - A server started with `--sidecar` and no `--` sees no reap: such a slot is quarantined,
    said once, and when every slot is, the server stops (exit 1).

- [#69](https://github.com/hireAlanAyala/kissly/pull/69)

  The server pairs only the process it started itself. Before, a READY from a process that
  process started (the `node` an `npx` or an `sh` around it had started) was paired, and the
  process the server reaps, the one whose end it can prove, was not the one that mapped the
  shared memory and ran the handlers.

  - Breaking, for every TypeScript project: the `.framework` start line, and the Dockerfile's,
    must become `node` itself. Change

    ```
    start = npx framework-sidecar $SHM $SOCK
    ```

    to

    ```
    start = exec node --import tsx node_modules/kissly/src/bin/framework-sidecar.ts $SHM $SOCK
    ```

    and, in the Dockerfile's `CMD`, `sh -c 'exec npx framework-sidecar "$SHM" "$SOCK"'` to
    `sh -c 'exec node --import tsx node_modules/kissly/src/bin/framework-sidecar.ts
    "$SHM" "$SOCK"'`. A server started with the old line stops at the first READY (exit 1) and
    says the line to use. Keep `exec`: where `sh` is dash (Debian, Ubuntu, the template's
    Docker image) `sh -c 'node ...'` forks, and where it is bash (macOS, Fedora) it does not,
    so a line without it can work on one machine and stop the server on another.
  - Not caught: a process that forks after it connected and leaves the shared memory to its
    child. An adapter must not do it.

- [#18](https://github.com/hireAlanAyala/kissly/pull/18)

  A server refuses a sidecar whose generated table is from another build. Before, a
  `handlers.generated.ts` from an older build with the same operations was accepted, and the
  server ran one build's routes and queries against another build's handlers.

  - The scanner writes a digest of the build (the project file and the manifest) into both;
    the sidecar states it in READY and the server compares it with its own.
  - Breaking: sidecar protocol 15, READY is 47 bytes. Failure records of protocol 14 are no
    longer replayed. `--project-zig` and `--manifest` are given together.
  - A server left running across `kissly build` refuses the sidecars it starts until it is
    restarted with the new build.

- [#17](https://github.com/hireAlanAyala/kissly/pull/17)

  An annotation runs the function written under it, whatever its name and whichever file it
  is in. Before, a `[handle]` above a function not named `handle` never ran and its writes
  were lost without a word, and two operations in one file ran the first one's functions.

  - The scanner reads the function under each annotation once, and every check of a phase's
    code reads that function's body: an expression-bodied arrow, an overload or `= other;`
    no longer gives a check the next function's body.
  - Zig handlers bind by annotation too. The scanner writes `handlers` into the project file,
    each phase the function under its annotation, in any file and under any name; two
    operations may share a Zig file, and a request's Zig `[handle]` may be skipped. Breaking:
    a hand-written `project.zig` names `handlers = generated.handlers`, where it named
    `handler_imports`.
  - Stricter source rules (breaking): a comment between an annotation (with its directives)
    and its function is refused, Zig's `///` included, so a comment goes above the
    annotation; an arrow whose body is an expression ends with `;`; a phase function takes
    no type parameters; a worker's or a cron's `[handle]` cannot be skipped; `[worker]` in a
    Zig file is refused.
  - The TypeScript table is exact: a skipped handle is written `handle: null`, the sidecar
    checks the whole table when it loads, and a CALL for an operation with no handlers fails
    instead of answering an empty page. A load error says whether the generated file is
    missing, a handler file is gone, or a function is no longer exported.
  - The fuzzer reads each native operation's message generator and `input_valid` from
    `fuzz_hooks` in `fuzz_messages.zig`, not from a handler file by fixed names, and refuses
    at compile time a native operation without an entry.

### Internals

- [#96](https://github.com/hireAlanAyala/kissly/pull/96)

  Three guards on what a request costs. Before, a request wrote about 400 KB whatever it used,
  for three weeks, at half the server's throughput, and no test said so.

  - `zig build ledger`, a gate: every write of a fixed size over 4096 bytes in the example's
    production server, read from the compiler's output by TigerBeetle's `copyhound.zig`, against
    `src/write_ledger.txt`, where each has a reason.
  - A snapshot, under `test-sidecar`, of the bytes a slot, a connection and the server hold.
  - `zig build scripts -- compare`: the throughput against the last commit measured. It fails
    under 0.93, and gives no verdict on a busy machine.

- [5c600e4](https://github.com/hireAlanAyala/kissly/commit/5c600e4)

  Remove unused `is_sse` flag from the framework's `FwCtx` handler context.
  No handler ever read it, and leaving it in place would have leaked into
  the batched CALL wire format and any future WAL persistence. Render-mode
  wrapping is purely a framework-side encode-time decision now.

- [6013ea2](https://github.com/hireAlanAyala/kissly/commit/6013ea2)

  Phase 0 foundation for the release-engineering plan: pre-flight inventory
  + namespace mapping + ops checklist + `-Dconfig-release` build options +
  decision docs (changelog format, package naming) + `upstream-tb-sha.txt`
  pinning the TB SHA we cp from. Establishes the substrate for
  every subsequent TB cp.

- [7fe91a2](https://github.com/hireAlanAyala/kissly/commit/7fe91a2),
  reverted in commit
  [d6e0e7e](https://github.com/hireAlanAyala/kissly/commit/d6e0e7e).

  Brief detour: `config_verify` was renamed to `config-verify` (kebab)
  for internal-consistency with `-Dconfig-release` / `-Dgit-commit`.
  Reverted to match TB exactly per default-toward-TB-shape — TB itself
  is internally inconsistent (snake for `config_verify`, kebab for the
  others) and we now mirror that asymmetry rather than diverge for
  cosmetic uniformity.

- [4a6464c](https://github.com/hireAlanAyala/kissly/commit/4a6464c)

  Phase 1: cp `tigerbeetle/src/multiversion.zig` verbatim into
  `src/framework/multiversion_full.zig`. New decision doc locks
  Kissly's own multiversion-format UUID; TB's UUID is an identity
  claim, not a code primitive, so our format gets its own.

- [e1328a1](https://github.com/hireAlanAyala/kissly/commit/e1328a1)

  Sync the release plan + roadmap with Phase 0/1 actuals. Plan now
  reflects every completed deliverable plus an effort-actuals table
  for future estimate calibration.

- [5ca0cb1](https://github.com/hireAlanAyala/kissly/commit/5ca0cb1)

  Phase 2: rename `multiversion_full.zig` → `multiversion.zig`, wire
  into the unit-test build target, and cp `vsr.Timeout` + the backoff
  helper from `tigerbeetle/src/vsr.zig` into `src/dte.zig`. Five
  backoff/RTT constants + `releases_max` (TB's `vsr_releases_max`,
  renamed to drop the TB-internal namespace) cp'd verbatim from TB.
  Earlier plan's split into separate `release.zig` + `multiversion.zig`
  was reverted: TB doesn't split; matching their structure was simpler
  and structurally cleaner.

- [66a033a](https://github.com/hireAlanAyala/kissly/commit/66a033a)

  Reframe Phase 3 of the release plan: initialize this CHANGELOG.md
  with a `## Kissly (unreleased)` heading per TB's `changelog.zig`
  first-run pattern. Phase 7 (the actual release cut) promotes the
  heading to a versioned one and fills the `Released:` date.

### TigerTracks 🎧

- TODO: pick song before release cut
