# Changelog

Breaking-change tracking: see GitHub issues labeled `breaking-change`.

## TigerWeb (unreleased)

### Safety And Performance

- [#123](https://github.com/hireAlanAyala/tiger_web/pull/123)

  A recorded request written as text carries the answer it was given, so the file says what was
  sent and what came back, and replay says whether your handlers still answer it so. A folder of
  such files is a set of tests: `tiger-web replay <folder>` replays each and says which differ.

  - `failures --export=<file>.json` writes the record's answer and the fingerprint of the
    handlers that gave it, and says the file holds the request's data. `replay <file>.json`
    compares the answer now with it, byte for byte, as for a record: exit 0 the same, 1 different,
    with what differs. A text with no answer is run and shown as before.
  - `tiger-web replay <folder>` reads every `*.json` in it, in the order of their names, refuses
    the run if any is not a CALL's text, then gives each to a process of its own: a line for each
    and the counts. Exit 0 every answer the same, 1 one differs, 2 a text refused or none carries
    an answer.
  - The text's version is 3. A text of version 2 is read as it was.

- [#112](https://github.com/hireAlanAyala/tiger_web/pull/112)

  A server that panics or faults stops, within 5 seconds, on every machine. Before, on 64-bit ARM
  Linux, some panics wrote one line of their stack without end: the server kept its port and its
  database and answered nobody, and nothing started it again because it had not ended. On any
  machine the same happened when its standard error was a pipe nobody read.

  - The words of a crash have a new line, `stack:`, with the bare addresses, before the functions
    and lines.
  - The CLI and `tiger-replay` stop the same way.

- [#111](https://github.com/hireAlanAyala/tiger_web/pull/111)

  Every failure says which kind it is, in every language: a throw, a failed `assert`, a limit the
  SDK refused at the call, or a CALL the SDK could not read. Under `tiger-web dev` an assertion
  stops the server, so that it is not missed, and a failure no longer costs a worker process.

  - A RESULT with the failure flag carries its class (`threw`, `assertion`, `limit`,
    `call_unreadable`) before its text, for a request's phase and for a worker's run. The failure
    record keeps it as the cause: `sidecar_failed` and `worker_failed` (a throw), and the new
    `sidecar_assertion`, `sidecar_limit` and `sidecar_call_unreadable`. `tiger-web failures`
    shows it as `class`, and reads each record by its own protocol: a record written before has
    no class, and says so.
  - Under `tiger-web dev` (`--failures-on-page`), an assertion stops the server once its record is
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

- [#107](https://github.com/hireAlanAyala/tiger_web/pull/107)

  The build holds a render to its handle's statuses both ways: a branch for each status the handle
  returns, and none for a status it does not. A misspelled or left-over branch stops the build,
  which names the status that was meant when one is near.

  - Breaking: a branch for a status the handle never returns is refused, `case "ok"` too, which
    the build asked for before. Remove it.
  - Breaking: only a test of `ctx.status` in the render itself counts. `const { status } = ctx`, or
    a test inside a function written in the render, no longer does: write `ctx.status`.
  - `storage_error`, a status nothing ever answered, is gone from every project's list.

- [#106](https://github.com/hireAlanAyala/tiger_web/pull/106)

  The SQL of a handler or a cron reads no clock and draws no randomness, as its code already did
  not. Before, `CURRENT_TIMESTAMP` or `random()` in a write gave other values when the same action
  was run again.

  - Breaking: such SQL fails its action and nothing is saved. Pass `ctx.now`, or a value drawn
    from `ctx.random`, as a parameter. The build refuses `CURRENT_TIMESTAMP`, `CURRENT_DATE`,
    `CURRENT_TIME`, `random()` and `randomblob()`; `'now'` in a date function is refused when it
    runs. In a Zig handler that stops the server.
  - Breaking: the build refuses a column in `schema.sql` whose `DEFAULT` is the time or random.
  - A worker's own SQL and a migration may still use both.

- [#105](https://github.com/hireAlanAyala/tiger_web/pull/105)

  An assertion is its condition alone and cannot be caught away; the SDK holds no helper of a
  shop's; handlers and workers run in UTC.

  - Breaking: `assert(condition: boolean)` takes no message, and only `true` or `false`. A failure
    names the file and line, and fails the phase or the worker's run even when the code catches it.
  - Breaking: `unreachable`, `price` and `shortId` are gone from `tigerweb-node`. Copy the ones you
    use.
  - Breaking for code that read the machine's time zone: it is UTC, whatever `TZ` says. Name another
    where you print a time.

- [#101](https://github.com/hireAlanAyala/tiger_web/pull/101)

  `tiger-web dev` says at once when it cannot work where it is run, and the guide says how to run
  Kissly on Windows (WSL 2) and on a Mac (a Linux virtual machine). Before, a project in a folder
  shared with the other system started and then did not see a saved file, and a machine without
  io_uring stopped only after the first compile.

  - `dev` refuses a project in a shared folder, WSL 1, a kernel with no io_uring, and io_uring
    turned off or blocked (Docker's default profile). Each refusal says what to do.

- [#97](https://github.com/hireAlanAyala/tiger_web/pull/97)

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

- [#92](https://github.com/hireAlanAyala/tiger_web/pull/92)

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

- [#95](https://github.com/hireAlanAyala/tiger_web/pull/95)

  The build refuses a handler's SQL that does not fit the project's tables. Before, a misspelt
  column passed the build and failed every request that ran it.

  - Each statement is prepared by SQLite on the tables `schema.sql` makes, with the refusals the
    server has (`src/framework/authorizer.zig`). New errors: `sql_column_unknown`,
    `sql_table_unknown`, `sql_not_prepared`, and `sql_values_count` for a call that gives another
    number of values than its SQL has parameters.
  - Breaking for a project whose SQL never worked: SQL that always fails is an error of the build,
    also where the handler catches it.
  - `schema_object_differs` and `schema_rows_differ` show the first difference from both sides.

- [#91](https://github.com/hireAlanAyala/tiger_web/pull/91)

  A new project type-checks, says once why its handlers do not load, and installs with no
  advisory. Before, `npx tsc --noEmit` gave 14 errors inside the SDK, and one mistake at load was
  printed again at every start of every sidecar process.

  - A project made before this needs Node's types to type-check:
    `npm install -D @types/node@22.19.17`.
  - A sidecar that cannot start writes why in the file `TIGERWEB_START_FAILURE` names. The server
    says it whole once, and in one line a minute while it goes on. Without the file it is printed
    at each start, as before.
  - tsx is 4.22.5, with esbuild 0.28.1.

- [#88](https://github.com/hireAlanAyala/tiger_web/pull/88)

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

- [#89](https://github.com/hireAlanAyala/tiger_web/pull/89)

  **Breaking.** A project's tables change in numbered migrations (`migrations/0001_name.sql`),
  which a start applies, each in one transaction with its record of it, and foreign keys are
  enforced. Before, a change to `schema.sql` never reached a database that existed, and a
  `REFERENCES` was not checked.

  - A database made before this has no record of migrations and is refused, unchanged. Reset it
    once: `tiger-web schema --db=<path> reset` deletes every row, and the next start makes a new
    one. `schema apply` is gone.
  - The build refuses migrations that do not make what `schema.sql` makes. A start refuses a
    database that is newer, that was changed by hand, or whose rows break a foreign key.
  - A second server on one database is refused: a deploy stops the old one first.
  - The write-ahead log's format is 6. A server from before this does not read its entries.

- [#83](https://github.com/hireAlanAyala/tiger_web/pull/83)

  A request process that sends a frame on its socket after its READY is given up on. Before,
  the server read such a frame as the answer to the CALL it names, while that CALL was still out
  in its shared-memory slot to the process: an answer it refused crashed the server (an
  assertion of the slot's hold), and a two-trip request's first answer went on to a second CALL
  on a slot still taken (an assertion too). Any paired process could stop the server.

  - Its connection is ended and its kill asked, as for a worker process that does the same:
    its requests get the failure page, nothing applied, and their slots are held until it is
    reaped. The TypeScript SDK and the Zig sidecars send only READY on the socket.

- [#70](https://github.com/hireAlanAyala/tiger_web/pull/70)

  The shared memory a process held is given back only when that process is reaped. Before, a
  request slot whose process's socket closed, or whose kill was asked, was given to the next
  CALL at once, and a worker's run was freed at its process's close: a kill is a signal queued,
  not a death, and the old process could still read the new CALL and write the answer area.

  - A request slot or a worker's run whose process closed, or whose kill was asked, is held
    until the supervisor reaps that process. Every close asks the process's kill, so a process
    that closed its socket and runs on holds its slots no longer than its SIGKILL takes.
  - A server started with `--sidecar` and no `--` sees no reap: such a slot is quarantined,
    said once, and when every slot is, the server stops (exit 1).

- [#69](https://github.com/hireAlanAyala/tiger_web/pull/69)

  The server pairs only the process it started itself. Before, a READY from a process that
  process started (the `node` an `npx` or an `sh` around it had started) was paired, and the
  process the server reaps, the one whose end it can prove, was not the one that mapped the
  shared memory and ran the handlers.

  - Breaking, for every TypeScript project: the `.tigerweb` start line, and the Dockerfile's,
    must become `node` itself. Change

    ```
    start = npx tigerweb-sidecar $SHM $SOCK
    ```

    to

    ```
    start = exec node --import tsx node_modules/tigerweb-node/src/bin/tigerweb-sidecar.ts $SHM $SOCK
    ```

    and, in the Dockerfile's `CMD`, `sh -c 'exec npx tigerweb-sidecar "$SHM" "$SOCK"'` to
    `sh -c 'exec node --import tsx node_modules/tigerweb-node/src/bin/tigerweb-sidecar.ts
    "$SHM" "$SOCK"'`. A server started with the old line stops at the first READY (exit 1) and
    says the line to use. Keep `exec`: where `sh` is dash (Debian, Ubuntu, the template's
    Docker image) `sh -c 'node ...'` forks, and where it is bash (macOS, Fedora) it does not,
    so a line without it can work on one machine and stop the server on another.
  - Not caught: a process that forks after it connected and leaves the shared memory to its
    child. An adapter must not do it.

- [#18](https://github.com/hireAlanAyala/tiger_web/pull/18)

  A server refuses a sidecar whose generated table is from another build. Before, a
  `handlers.generated.ts` from an older build with the same operations was accepted, and the
  server ran one build's routes and queries against another build's handlers.

  - The scanner writes a digest of the build (the project file and the manifest) into both;
    the sidecar states it in READY and the server compares it with its own.
  - Breaking: sidecar protocol 15, READY is 47 bytes. Failure records of protocol 14 are no
    longer replayed. `--project-zig` and `--manifest` are given together.
  - A server left running across `tiger-web build` refuses the sidecars it starts until it is
    restarted with the new build.

- [#17](https://github.com/hireAlanAyala/tiger_web/pull/17)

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

- [#96](https://github.com/hireAlanAyala/tiger_web/pull/96)

  Three guards on what a request costs. Before, a request wrote about 400 KB whatever it used,
  for three weeks, at half the server's throughput, and no test said so.

  - `zig build ledger`, a gate: every write of a fixed size over 4096 bytes in the example's
    production server, read from the compiler's output by TigerBeetle's `copyhound.zig`, against
    `src/write_ledger.txt`, where each has a reason.
  - A snapshot, under `test-sidecar`, of the bytes a slot, a connection and the server hold.
  - `zig build scripts -- compare`: the throughput against the last commit measured. It fails
    under 0.93, and gives no verdict on a busy machine.

- [5c600e4](https://github.com/hireAlanAyala/tiger_web/commit/5c600e4)

  Remove unused `is_sse` flag from the framework's `FwCtx` handler context.
  No handler ever read it, and leaving it in place would have leaked into
  the batched CALL wire format and any future WAL persistence. Render-mode
  wrapping is purely a framework-side encode-time decision now.

- [6013ea2](https://github.com/hireAlanAyala/tiger_web/commit/6013ea2)

  Phase 0 foundation for the release-engineering plan: pre-flight inventory
  + namespace mapping + ops checklist + `-Dconfig-release` build options +
  decision docs (changelog format, package naming) + `upstream-tb-sha.txt`
  pinning the TB SHA we cp from. Establishes the substrate for
  every subsequent TB cp.

- [7fe91a2](https://github.com/hireAlanAyala/tiger_web/commit/7fe91a2),
  reverted in commit
  [d6e0e7e](https://github.com/hireAlanAyala/tiger_web/commit/d6e0e7e).

  Brief detour: `config_verify` was renamed to `config-verify` (kebab)
  for internal-consistency with `-Dconfig-release` / `-Dgit-commit`.
  Reverted to match TB exactly per default-toward-TB-shape — TB itself
  is internally inconsistent (snake for `config_verify`, kebab for the
  others) and we now mirror that asymmetry rather than diverge for
  cosmetic uniformity.

- [4a6464c](https://github.com/hireAlanAyala/tiger_web/commit/4a6464c)

  Phase 1: cp `tigerbeetle/src/multiversion.zig` verbatim into
  `src/framework/multiversion_full.zig`. New decision doc locks
  TigerWeb's own multiversion-format UUID; TB's UUID is an identity
  claim, not a code primitive, so our format gets its own.

- [e1328a1](https://github.com/hireAlanAyala/tiger_web/commit/e1328a1)

  Sync the release plan + roadmap with Phase 0/1 actuals. Plan now
  reflects every completed deliverable plus an effort-actuals table
  for future estimate calibration.

- [5ca0cb1](https://github.com/hireAlanAyala/tiger_web/commit/5ca0cb1)

  Phase 2: rename `multiversion_full.zig` → `multiversion.zig`, wire
  into the unit-test build target, and cp `vsr.Timeout` + the backoff
  helper from `tigerbeetle/src/vsr.zig` into `src/tiger_web.zig`. Five
  backoff/RTT constants + `releases_max` (TB's `vsr_releases_max`,
  renamed to drop the TB-internal namespace) cp'd verbatim from TB.
  Earlier plan's split into separate `release.zig` + `multiversion.zig`
  was reverted: TB doesn't split; matching their structure was simpler
  and structurally cleaner.

- [66a033a](https://github.com/hireAlanAyala/tiger_web/commit/66a033a)

  Reframe Phase 3 of the release plan: initialize this CHANGELOG.md
  with a `## TigerWeb (unreleased)` heading per TB's `changelog.zig`
  first-run pattern. Phase 7 (the actual release cut) promotes the
  heading to a versioned one and fills the `Released:` date.

### TigerTracks 🎧

- TODO: pick song before release cut
