# Found 2026-12-07: defects in work counted as done

Moved here whole from `todo.md` on 2027-01-02, which was full.


Found while checking the architecture chat's answers about the next
tasks against the repository. "Run" means a
test showed it; "read" means it was found in the code and not run.
An item ticked off was fixed after; how is said at its end.

- [x] **The server stops when a sidecar's link closes while a two-trip
  mutation waits for the turn** (run; Debug and ReleaseSafe). Closing
  cancels the holder, giving back the turn resumes the waiter, and the
  waiter sends on the closing link: `sidecar_on_close`, `cancel_slot`,
  `drain_suspended_after_dispatch`, `resume_mutation_waiter`,
  `send_handle_render_for_slot`, then `assert(owner != 0)`
  (`src/dte/sidecar_dispatch.zig:255`). With the waiter in slot
  0 it is the `unreachable` at `src/dte/server.zig:3985`, whose
  comment says `.execute_route_prefetch` never lasts across the close.
  A sidecar crash, the 5 s response timeout, or `kissly dev`
  restarting the sidecar on a save all close the link, and
  `create_order` in the TypeScript example takes two trips. Shown by
  simulation tests in a scratch copy. Fixed: the close answers the
  waiting slot 503 too (since 2026-12-10: the failure page, nothing
  applied), and wakes nothing until every slot on the
  closing sidecar is reset; three "mutation turn" tests in
  `src/sim_sidecar.zig` (close with the waiter in either slot, and the
  response timeout).
- [x] **The response timeout always closes sidecar connection 0** (run,
  two sidecars): `timeout_sidecar_response` calls
  `terminate_sidecar_connection(0)` (`src/dte/server.zig:4083`)
  whichever channel the stuck slot is on. The stuck request stays
  pending, the healthy process is cut off, and the timeout fires again
  every tick. A CLI-built project has one sidecar, so only repository
  builds with more than one meet it. Fixed: the timeout closes the
  connection of the process the stuck CALL was given to, and counts
  from each CALL. Review of the fix found that a two-trip mutation that
  waited for the turn behind the stuck one was timed from its first
  CALL, so once the turn passed, its own healthy process was closed a
  tick later; its second CALL now restarts the clock. Sim tests "the
  response timeout closes the process that does not answer, not
  another" (the stuck request in slot 0 on connection 1, so slot and
  connection differ) and "a mutation that waited behind a stuck one is
  timed from its own CALL"; each fails without its fix, on every seed
  tried.
- [x] **The TypeScript reader misreads row sets with NULLs** (run:
  bytes written by `query_raw` read by `readRowSet` in
  `packages/ts/src/serde.ts`). Values carry no tag, and each column's
  type is taken from the first row (`src/dte/storage.zig`).
  `NULL` then `'ab'` reads as two nulls and leaves 4 bytes behind, so
  the next row set in the frame is misread; `'ab', NULL, 'cd'`
  throws; `SUM` over no rows throws; an empty BLOB throws. Every
  sidecar prefetch and worker query takes this path. `row_format_fuzz`
  checks Zig against Zig and the example schema is NOT NULL
  throughout, which is why nothing caught it.
  `docs/internal/sidecar-protocol.md` also gives the column layout wrongly
  (the code writes the tag, a 2-byte name length, then the name).
  Fixed (protocol version 8): each value carries its own tag, as the
  guide already said and as a parameter does, and a column is its name
  alone; an empty blob is read from SQLite as a blob, not NULL (it has
  no pointer). The cross-language vector has NULLs before and after
  values and a float in a column of integers; `query_raw` has a test
  through SQLite; `row_format_fuzz` gives each cell a type of its own.
- [x] **Multi-line HTML in a Datastar response arrives cut to its
  first line** (read): `encode_patch_event` writes one `data: elements`
  line before the whole fragment (`src/dte/sse.zig`), and in the
  SSE format every line needs its own `data:`. No page in the
  repository sends a Datastar request yet. Done 2026-12-11: one
  `data: elements` line per line, at CR LF, CR or LF (the signals
  event likewise), as Datastar's client reads them (its `fetch.ts`).
  A line break costs 15 bytes in the event, so a Datastar page fits by
  its encoded size (`http_response.page_fits`); the worst case, a page
  of only line breaks, fits up to 4,071 bytes in a connection's buffer
  and 8,167 in a large one, and over that is refused whole like any
  page over its limit. Sim tests on both paths, encoder unit tests,
  and an encode-then-read round trip in `render_fuzz`.
- [x] **TypeScript projects have no sessions** (read). Done
  2026-12-11 (`docs/internal/decision-sessions.md`): every CALL names
  the visitor and the user, a handle signs in or out, and a person's
  user id is no longer the first browser's (the example makes the user
  once, by email). What was found: The CALL carries
  no identity, so a handler never learns who is asking, and the server
  neither reads nor issues the cookie for sidecar operations. A
  TypeScript handler that returns `sessionAction` on a two-trip
  operation reaches `assert(user_id != 0)` in `format_cookie_header`
  (`src/dte/http_response.zig`) with a zeroed message, and the
  server stops. The example's login never asks for a session. On the
  Zig path, logging in re-signs the browser's anonymous id, so a
  person's id is that of the first browser they logged in from.
  Run (2026-12-09): the `sidecar_answer` fuzzer reproduces the stop
  (seeds 7 and 2 with `session_actions_sent = true` in
  `src/sidecar_answer_fuzz.zig`). It leaves session actions out until
  this is decided.
- [x] **A long two-trip prefetch can stop the server** (read; then
  run in a sim: `index out of bounds: index 4167, len 4113` in
  `execute_prefetch_query`). Declarations longer than `route_buf`
  (1 + 16 + body_max: 4,113 bytes for a TypeScript project) were cut
  with only a warning, and `execute_prefetch_query` skipped parameters
  without bounds checks, then sliced past the data. By arithmetic:
  `GET /products?q=` with 3,956 to 4,084 characters on the TypeScript
  example. Fixed: declarations that do not fit are refused whole (503,
  as an over-long route body is; since 2026-12-10 the failure page,
  trying again will not help), and a declaration is read by
  `parse_prefetch_declaration`, whose parameters go through
  `protocol.skip_params` (bounds-checked, fuzzed) instead of an
  unchecked copy of it. The log reader (`skip_writes_section`) and the
  replay tool had the same copy and use it too. Sim tests "2-RT:
  declarations longer than the slot holds are refused, not cut" and
  "2-RT: a declared parameter that runs past the RESULT fails the
  request", and a unit test of `skip_writes_section`; each fails
  without its fix. The limit itself, left to the owner then, was
  decided with the others (`docs/internal/decision-bounded-work.md`) and put in on
  2026-12-09 (425a837): declarations have a buffer of their own of
  128 KiB, and a prefetch declares at most 16 queries on every side;
  the slots moved to the heap first. The 4,000-character search is
  served (sim test "2-RT: a search of 4,000 characters on the
  TypeScript example is served").
- [x] **SQL from a sidecar can stop the server** (read, found
  reviewing the fix above; not run). Every SQL a sidecar sends, a
  prefetch declaration, a write or a worker's query, reaches
  `Storage.prepare_raw` (`src/dte/storage.zig`), which asserts
  the SQL is not empty and unwraps the statement SQLite prepared. For
  text that holds no statement (" ", "-- x") SQLite answers OK with no
  statement, so the unwrap stops the server too. And `bind_raw_params`
  casts SQLite's placeholder count to a byte, so SQL naming placeholder
  256 or higher (`?300`) stops it as well. The TypeScript sidecar
  refuses none of these in a prefetch, and only empty SQL in a worker.
  To do: `prepare_raw` answers null when nothing was prepared, the
  parsers refuse empty SQL instead of asserting it, and a placeholder
  count over 255 fails the query.
  Fixed (2026-12-09, 81bbe06): each fails the query or write through
  the failure its path had, with a warning; SQL is 1 to 4,096 bytes on
  every path, and more than 255 parameters fail the query. Sim tests
  for six SQL texts on the three paths (`src/sim_sidecar_sql_values.zig`);
  with each fix reverted, 13 cases stopped the server.
- [x] **A RESULT that counts writes but carries them cut short stops
  the server** (read, found reviewing the fix above; not run).
  `copy_writes_section_into_slot` (`src/dte/server.zig`) stops at
  a write that runs past the RESULT, or past the slot's buffer, without
  refusing the RESULT, so a mutation can reach `execute_parsed_writes`
  with a write count of 1 and no bytes, which it asserts against. A
  mutation's handle RESULT `[00 00][00][01][00]` does it. To do: refuse
  the RESULT when its writes section is shorter than its count says.
  Fixed (2026-12-09, ff9dd70): the answer is copied whole and read in
  place, and refused whole, nothing applied, when a write is cut short
  or over a limit. Sim tests for each refusal
  (`src/sim_sidecar_answers.zig`); each stopped the server without
  its fix.
- [x] **A value over 4 KB read by a sidecar's query stops the server**
  (read, 2026-12-07; not run). `protocol.write_value` asserted that a
  text or blob was at most `cell_value_max` (then 4,096 bytes), and
  `Storage.query_raw` hands it whatever SQLite returns. So a two-trip
  prefetch, a one-trip prefetch or a worker query that returns a longer
  value stops the server: `SELECT group_concat(name) FROM products`
  over a few hundred products, or a description a write stored (write
  parameters have no limit). To do: a value over the limit fails the
  query (500; since 2026-12-10 the failure page) instead of asserting. Whether 4,096 is the right limit
  for a value is part of the owner's limits decision.
  Fixed (2026-12-09, 181d132): `cell_value_max` is 65,535, for a value
  read and a parameter written; a longer value read fails the query
  with a warning naming the column. Sim tests for a value at the limit
  carried byte for byte and over it, for prefetches and worker queries;
  a scaffolded project stores and reads back 60,000 bytes.
- [x] **The TypeScript sidecar runs a handler with rows missing** (read,
  2026-12-07, found reviewing the limits). When a row set the server
  sent cannot be read (a value over the sidecar's own 4,096-byte limit,
  or any malformed row set), `dispatchHandleRender` logs the error and
  goes on (`packages/ts/src/sidecar.ts`, the `readRowSet` catch): that
  query's key and every later one are missing from `prefetched`, and
  handle and render run as if those rows did not exist, answering 200
  and perhaps writing on that basis. The worker path rejects instead.
  To do: fail the request.
  Fixed (2026-12-09, 5634944): rows that cannot be read fail the
  request before the handler runs (`prefetchedRead`, `answer.ts`).
  Tested in `packages/ts/test/sidecar_limits_test.ts`.
- [x] **The TypeScript sidecar cuts a page that does not fit its
  answer** (read, same review). The page is encoded into what is left
  of the 256 KiB result buffer with `encodeInto`, whose `read` is never
  checked, and the overflow check after it cannot fire. The cut page
  arrives as a valid, shorter answer; the server then cuts it again to
  the room left in the slot (`copy_html_remainder_into_slot`). With
  large writes the writes commit and the browser gets part of a page,
  with 200. To do: the SDK refuses a page that does not fit.
  Fixed (2026-12-09, 5634944 and ff9dd70): the SDK refuses at the
  render a page that does not fit what the answer has left, or is over
  `page_max`; the server cuts nothing and refuses an over-limit page
  whole. Shown by `sidecar_limits_test.ts` and by a scaffolded project
  (the request fails and its write is absent).
- [x] **A Zig handler's writes are not bounded, and the log record
  drops or corrupts what does not fit** (read, same review).
  `WriteView.execute` runs the SQL and then records it: past the record
  buffer it skips the record without a word; a parameter that does not
  fit leaves its type tag without its value, still counted; a 256th
  write overflows a byte counter; a record near 256 KiB fails an
  assertion when the entry is prepared (`src/dte/storage.zig`,
  `src/dte/wal.zig` `prepare_writes`). A skipped or corrupt
  record makes the log disagree with the database. Zig handlers only.
  Fixed (2026-12-09, 0bedee8): a native handle is held to a sidecar's
  limits (21 writes, 65,535-byte values, writes and dispatches within
  one log body; SQL length and parameter count are compile errors). A
  write over a limit is not run, and the request is rolled back and
  failed, nothing logged. Sim tests at and over each limit
  (`src/sim_sidecar_native.zig`); against the commit before, two
  stopped the server and two answered 200 with the log wrong.
- [x] **An async TypeScript handle loses its writes and reports
  success** (read, 2026-12-07, found taking stock of what a developer
  has). `dispatchHandleRender` takes the Promise an async handle
  returns as an object (`packages/ts/src/sidecar.ts`): its status reads
  as `ok`, writes made after the first `await` land after the answer is
  built and are cleared by the next request, and a rejection goes
  unhandled. The scanner refuses `async` only in a prefetch. An async
  render is sent as the text `[object Promise]`. To do: the scanner
  refuses an async handle or render, and the sidecar refuses a Promise.
  Fixed (2026-12-10, dbdae02): an async route, prefetch, handle or
  render is refused by the build, when the sidecar loads the handlers,
  and a promise one returns at the call (`packages/ts/src/synchronous.ts`).
- [ ] **A prefetch written as an arrow with an expression body is read
  with the next function's body** (found 2026-12-10). For
  `export const prefetch = (msg, db) => none;` (an expression, not
  `=> ({`), the scanner takes the next `{` of the file as the
  prefetch's body. If a worker follows in the same file and its body
  `await`s, as a worker's does, the prefetch is refused as one that
  waits. The check of `async` in its declaration was fixed the same day
  (it stops at the `=>`); its body was not. Fixing it means changing
  how the scanner finds where a function's body starts
  (`function_body_open` in `annotation_body_checks.zig`): an arrow whose
  body is an expression has no brace of its own.
- [x] **A sidecar stuck in a synchronous loop is never replaced**
  (read). The response timeout closes its connection, and the
  supervisor has no kill: it waits for the process to exit, which a
  sidecar does when it sees its control socket close
  (`src/dte/supervisor.zig`, `Process.step`). A blocked event
  loop never sees it, so the process stays, hung, and no other is
  started in its place. The comment on `pending_since` said "SIGKILL
  if exceeded" (corrected). Fixed (2026-12-10): the bus asks the
  kernel for the peer's pid at accept; a process given up on for
  cause (timeout, violation) is named by the server and killed by
  main.zig, its process group under the supervisor, the pid itself
  under `dev`; no worker is sent while a kill is not yet done
  (`decision-sidecar-fault-model.md`, "Killing a sidecar the server
  gave up on"). Held by `sim_sidecar_lifecycle.zig` and by two
  `test-project` tests with a handler in `for (;;) {}`. Since
  2026-12-23 by the id the supervisor started the process with, not a
  pid ("Killing a sidecar: only its parent signals it").
- [ ] **The request that timed out is told "try again", like the ones
  queued behind it on the same sidecar** (read, 2026-12-10). Every
  request waiting on a sidecar that is given up on gets the failure
  page, nothing applied; for the one whose handler hung, trying again
  hangs again. Telling it apart from those that were only waiting
  needs the sidecar to say which CALL it is running.
- [ ] **Sim runs at the same time break each other** (seen by the
  reviewers of the timeout fix, running tests in parallel; not rerun
  here). The worker sim tests share one log file,
  `/tmp/framework_sim_sidecar_worker_test.wal` (`src/sim_sidecar.zig`), so
  a second run, say the gates beside another test run, fails a worker
  test with a lineage mismatch.

Found 2026-12-09, putting the limits in (`docs/internal/decision-bounded-work.md`):

- [ ] **A read operation's Zig handle writes outside a transaction**
  (read). A handle that is not a mutation gets a write view with no
  transaction (`commit_handle`, `src/dte/server.zig`): its
  writes, or those made before a refusal, commit one by one, and none
  is logged. The scanner decides from the source which handlers write.
- [x] **A `u64` parameter above the signed 64-bit maximum stops the
  server** (read): `bind_param` and `record_param`
  (`src/dte/storage.zig`) cast it to `i64` unchecked. Mended: the
  request fails, and its record says which value. It was so of a handler
  compiled into the server alone, which only the reference shop has; a
  project's Zig program refused such a value already (`Encoder.value`,
  `packages/zig/src/statement.zig`), and so does TypeScript
  (`src/project_tests_whole_numbers.zig`). Held by
  `src/sim_sidecar_native.zig`, "a whole number past SQLite's".
- [x] **A worker QUERY that cannot be parsed is never answered**
  (read): `handle_query` (`src/dte/worker_dispatch.zig`) logged it
  and returned, so it was read and logged again on every poll until the
  worker's deadline. Gone: `query_take` ends the run as failed at once
  (`query_malformed`). Held by that file's test "a turn with no QUERY of
  its run cuts the run short, unanswered" and by its fuzzer.
- [x] **SQLite prepares only the first of several statements** (read):
  `prepare_raw` ignored the rest, so `SELECT 1; DELETE …` ran the
  `SELECT` and dropped the `DELETE` without a word. The build refuses
  SQL that is written in the call (`sql_two_statements`). Mended for the
  rest, whose text the build does not know: the statement is refused as
  it runs, in every language, and the request fails. Held by
  `src/dte/statement_cache_test.zig`, "a text of two statements".
- [ ] **`Connection: close` is ignored on a sidecar operation's
  response** (run, during the pool measurement): the server answers
  keep-alive and leaves the connection open. The render sets the
  connection's flag from the response's (`commit_render_sidecar`,
  `server.zig`). The native render does the same (`commit_render`);
  not run there.
- [ ] **A new connection waits about 10 ms for its first response on a
  LAN** (run, same): the median was exactly the 10 ms tick. Not
  investigated; perhaps the same as "a new connection is accepted on
  the next tick" above.
- [ ] **A Zig handler's typed read cuts a text longer than its field**
  (read): `read_column` (`storage.zig`) warns and truncates. A
  sidecar's read of the same value fails the query instead.
- [ ] **A Zig handler's page over the send buffer stops the server**
  (read): the HTML writer's assertion (`html.zig`), or the panic in
  `encode_response` (`src/app.zig`). A native page does not borrow
  from the pool, and a Datastar page renders into a 64 KiB scratch
  buffer first.
  Partly fixed (2026-12-10, da17a4c): a Datastar page that fits the
  scratch buffer but not the response (65,137 to 65,536 bytes) is
  answered with the failure page, "saved" only if the commit kept a
  write or dispatched a worker; the server checks every page before
  `encode_response`, so its panic is no longer reached. Open: a page
  past its render buffer (65,152 bytes for a navigation, 65,536 for
  Datastar) still stops the server at the HTML writer's assertion.
- [x] **The CI example script stops before its freshness check** (run:
  the two files differ): `src/scripts/ci.zig` compares
  `examples/ecommerce-ts/schema.sql` with
  `examples/ecommerce-zig/storage/schema.sql` before it checks the
  generated files, and the TypeScript schema has six worker columns
  the shop's lacks. Fixed 2026-12-10: see "CI on the 2026-12-10 push"
  below. The comparison itself is gone the same day: the two shops'
  schemas are no longer meant to be the same
  (`docs/internal/decision-two-shops.md`).
- [ ] **`cli.zig` has no test** (read): no test block and no test
  binary, so the `.framework` parser is tested only through
  `test-project`.
- [ ] **`query_dispatch_fn` in `src/app.zig` has no caller** (read),
  kept for an interface check.
- [ ] **`serde.ts` still has unused frame helpers** (read):
  `readFrameLength` and `writeFrameHeader`.
- [ ] **No fuzzer reaches a native handle's write refusal** (read): the
  shop's handlers cannot exceed the limits. It would take a test-only
  handler in the shop's project.

Reported by the same checks and not yet looked at again:

- [x] TypeScript render output over about 64 KB stops the server (the u16
  length at `src/dte/server.zig:3136`, or the send-buffer panic
  in `src/app.zig`). A writes section over about 64 KB does too, by
  reading (2026-12-07): the slot's handle buffer is 105,824 bytes but
  its offsets and lengths are 16 bits (`copy_writes_section_into_slot`
  casts them). Writes past the buffer are cut and then fail (500).
  Fixed (2026-12-09, ff9dd70 and a6ca9bb): one 262,134-byte answer
  buffer with 32-bit offsets; a page up to 130,688 bytes borrows a
  large buffer from the pool, and one over it is refused whole. Sim
  tests for writes over 64 KiB read back byte for byte and for pages
  at and over each budget. A Zig handler's page is not covered: see
  the items of 2026-12-09.
- The build plans a query assigned inside an `if` or a `while` for
  one trip, and the server then runs it on every request.
- The scanner (taking stock, 2026-12-07): a status returned through a
  variable was not seen (refused since 2026-12-22,
  `status_not_literal`); more than 16 statuses in one handle fail
  an assertion in the scanner; a mistyped phase word (`[hanlde]`) is
  read as an ordinary comment; render SQL is checked as reads, but the
  sidecar gives render no `db`.
- [x] The C addon, given a result larger than the slot, skips the copy but
  still publishes the result's length and computes its checksum over
  that many bytes, reading past the slot (`packages/ts/native/shm.c`;
  noted by the limits review, not checked). Fixed (2026-12-09,
  5634944): a result longer than the slot is not written and no length
  is published; the addon throws. Test in
  `packages/ts/test/shm_poll_test.ts`.
- ~~`kissly schema reset` leaves the log and SQLite's `-wal` and
  `-shm` beside the new database, and the next start is refused.~~
  Done (2026-12-25): it deletes them and empties the log
  (`src/schema_command.zig`).
- ~~A worker past its deadline that then queries the database waits,
  keeping a sidecar core busy, until its slot is given to another.~~
  Done (2026-12-17): its slot is `stopping` and given to no other run;
  its process aborts `ctx.signal` and is killed after
  `worker_stop_grace_ms`.
- None of the commits since 2026-05-31 has been pushed, so CI has run
  on none of them; that day's run failed.

Documents that contradict the code: `docs/guide/live-partial-updates.md`
(a builder deleted in March; rewritten 2026-12-11), `docs/guide/pagination.md`,
`docs/guide/scaling.md`, `docs/internal/sidecar-protocol.md` (its 8 slots
are the code's again since 2026-12-31), and the inbox, tick and outbox loop that CLAUDE.md still
describes, removed 2026-04-04. Seen 2026-12-09: CLAUDE.md's logging
section names `timeout_idle` in `server.zig` and a "timed out" mark;
neither exists (the idle timeout is `connection_bounds.zig`'s, since
2026-12-26; its marks begin "bound:"). Its Quick
Reference points to `docs/plans/benchmark-tracking.md`, which does
not exist.

Found 2026-12-10, with the failure page (da17a4c,
`src/dte/failure_page.zig`, `docs/internal/decision-bounded-work.md`):

- [ ] **A project gives its own failure page.** Owner, 2026-12-10:
  wanted later, not allowed yet. The page is generic and plain, fixed
  at comptime.
- [x] **A failure page carries no cookie** (read): it is a fixed
  response with no `Set-Cookie`, so a session action on the same
  response (a login, a logout, a new visitor's cookie) is lost with the
  page. Done 2026-12-11: a new visitor's cookie is on every failure
  page, and the page of writes saved and not shown carries the
  session's change too.
- [x] **A sidecar's failure flag is answered "try again"** (read).
  Done: it is answered `failed`. Every flag comes from a sidecar that
  ran the request and refused it, and the same request fails the same
  way; no protocol change was needed (`docs/internal/decision-sidecar-fault-model.md`).
- [ ] **A Zig handler's query that fails returns null, the same as not
  found, so it never reaches the failure page** (read).
  `Storage.query` (`src/dte/storage.zig`) returns null for any
  step that is not a row: no row, busy, an error, corruption.
  `query_all` stops at a step that fails and returns the rows read
  before it, so a failure reads as fewer rows. A handler cannot tell a
  failed read from an empty one, and answers as for missing data.
- [x] **A protocol violation did not restart the sidecar** (read). Done:
  the server closes the connection of the process that sent it
  (`docs/internal/decision-sidecar-fault-model.md`).
- [x] **A worker completion whose answer is refused was delivered three
  times** (read). Done: it is dead at once, not delivered again, to the
  same process or to one replacing it (`docs/internal/decision-sidecar-fault-model.md`).
  Since 2026-12-17 there are no completions: a named operation that
  does not commit is followed by the failure operation, and a failure
  operation that does not commit ends the dispatch dead.
- [ ] **Four refusals the SDK does not make at the call** (read), so
  they fail their request and keep the sidecar instead of closing it:
  a dispatch naming no worker (`worker.<name>` takes any name at run
  time), writes or dispatches from a read (the SDK does not know which
  operations write), a Datastar page between 130,672 and 130,688 bytes
  (the SDK checks only a full page's budget), a two-trip route body
  over `body_max` (READY does not check that the SDK's `bodyMax` is the
  server's). Each closes once the SDK refuses it at the call with the
  server's bound: the worker names and which operations write in the
  generated registry, the request's kind in the CALL, `body_max` in
  the READY checksum.
- [x] **`zig/download.win.ps1` still names only the mirror that was
  unreachable on 2026-12-10.** Done 2026-12-31: it has the sources and the
  limit of `zig/download.sh`, held by a test. It was not run on Windows.
- [x] **CI on the 2026-12-10 push failed in every job at the compiler
  download.** `zig/download.sh` fetched Zig only from the mirror, which
  now redirects to a host that resets the connection; the CLI
  (`src/toolchain.zig`) had the same single source, so a new user's
  first build failed too. Done: both try the mirror, then ziglang.org,
  and check the same SHA-256 whichever answered.
- [x] **CI on the 2026-12-10 push, once the compiler downloaded
  (run 48514195400), failed for three more causes.**
  - [x] `smoke`: tidy's "no large blobs" test reads the whole history
    and refuses a shallow clone; the job checked out at depth 1. Done:
    the checkout fetches the full history (TigerBeetle's
    `fetch-depth: 2147483647`). No other job runs tidy. A developer's
    clone is never shallow, so the gates cannot see this; the comment
    in `ci.yml` says why the depth is there.
  - [x] `clients` on macOS: `macos-latest` is now macOS 26 (Xcode
    26.6). From the 26.4 SDK on, libSystem's stub lists only
    arm64e-macos, and Zig 0.14.1 does not match it (fixed in Zig by PR
    #31673, after 0.14.1), so the build runner fails to link
    (`undefined symbol: _abort`). Done: the job is pinned to
    `macos-15`; back to `macos-latest` when Zig is upgraded past the
    fix. Not tested here (no Mac): the next push is the test.
  - [x] `clients` on Linux: the two shops' schemas differed (bf4f105,
    2026-12-05, added six worker columns to the TypeScript one only).
    da9cbed made them the same bytes: the six columns in the Zig
    shop's `storage/schema.sql` too, at schema version 4 (the v3
    migration displaced). Reversed the same day (owner, 2026-12-10):
    the two shops no longer share a schema, so the comparison is
    removed and the Zig shop's `schema.sql` and `project.zig` are back
    to what they were before da9cbed (version 3 and its migration).
    The decision: `docs/internal/decision-two-shops.md`; what syncing
    could have given and never did: "A differential test of the two
    runtimes on a common core of the shop" below.
  - [x] The gates did not catch the schema. da9cbed moved the
    comparison from `ci.zig`'s example section (after `npm install`)
    to `ci -- smoke`; it is now removed altogether (above). Kept from
    that fix: the gates run `ci -- smoke`, a new `ci -- scan` (the
    canonical scan with `--registry-check` and its freshness check,
    now ordered after the scan), and `bench`. What CI still runs
    beyond the gates is listed at the top of `src/scripts/gates.sh`.
- [x] **`devhub` on main fails after 21 minutes: the coverage run of
  the `wal_recovery` fuzzer passes the script's 10-minute limit**
  (run 48514195400). Metrics ran and were uploaded (6 minutes);
  coverage then ran every fuzzer under kcov at
  `--events-max=100000`, and `kcov ... fuzz --events-max=100000
  wal_recovery 92` was stopped by `shell.exec`'s default timeout
  (`ExecTimeout`, `devhub.zig` `devhub_coverage`). The fuzzer was
  added on 2026-12-05 and never ran in devhub before this push. Pages
  was not deployed. Done: each fuzzer has its own count under kcov
  (`coverage_events_max` in `devhub.zig`, as TigerBeetle's devhub
  names one per command), with its measured time; a fuzzer without one
  does not compile. `wal_recovery` runs 10,000 events: its work grows
  faster than its events (the log and its transactions grow; each
  restart reads all of it), 8.7 s under kcov here, 24.4 s at 20,000.
  The others stay as they were; the slowest is `row_format`, 39.7 s at
  100,000. `sidecar_answer` (10,000 events, 3.7 s here) runs after
  `wal_recovery` and so has never run in devhub on CI. Measured on this
  workstation (kcov 43); CI's times are not known until the next push.
- [x] **`clients` on macOS (run 48523276263, once `macos-15` linked):
  `./zig/zig build` failed twice.**
  - [x] `run patchelf failure ... FileNotFound` in `native-addon`. The
    Linux addons were built for a bare `x86_64-linux`, which Zig
    resolves to musl, whose dynamic libc is `libc.so`; f33a8ed
    (2026-05-04) renamed that entry to `libc.so.6` with `patchelf` after
    the link, on every host, so a Mac (or any machine without patchelf)
    could not build the repository. CI's Linux runners passed only
    because their image happens to carry patchelf: no workflow installs
    it. Done: the Linux addons are built for `-linux-gnu.2.27`, as
    TigerBeetle's Node client is; they need `libc.so.6` (and
    `libpthread.so.0`, `librt.so.1`) from the link, and nothing runs
    after it. `kissly build` on a user's machine never needed
    patchelf (the CLI carries the addon; the server build does not
    touch it). Not done: no musl addon, so the sidecar does not load on
    Alpine (the musl build it used to be was renamed to glibc's anyway).
  - [x] `src/zig_sidecar.zig:219: type 'void' has no members`: 576a000
    (2026-12-05) checked the control socket with `MSG.DONTWAIT`, which
    Zig's darwin `posix.MSG` does not have. Done: the socket is made
    non-blocking (`fcntl`) after READY, and `recv` takes no flags.
  - Cross-compiled from Linux for `aarch64-macos` and `x86_64-macos`,
    after both fixes, everything clean: `zig build` (install: the CLI,
    `kissly`, fuzzers, scripts, `zig-sidecar`), `native-addon`, the
    TypeScript example's server through `build_project.zig` (Debug and
    ReleaseSafe), `unit-test-build`, and the `test-project` binary
    (compiles; cannot run here).
- [ ] **macOS: what only a Mac can tell** (read, not run):
  - Every test in `src/project_tests.zig` skips on anything but Linux,
    with no reason given, so on macOS `test-project` runs nothing. The
    macOS leg checks only the build, the example's build, the addon
    rebuild, a scaffold and `kissly dev --timeout=3` with `sleep` as
    the sidecar: the real sidecar never loads the addon there, and no
    request reaches a server on a Mac in CI.
  - The SHM regions (`shm_bus.zig`, `worker_dispatch.zig`, the addon):
    `shm_open` + one `ftruncate` + `mmap`, which macOS allows once per
    object (a second `ftruncate` fails there; none is made). Names are
    `/framework-<port>[-workers]`, under macOS's 31-byte limit; the addon
    gets the same leading slash. Unverified.
  - The server's IO is kqueue (`io/darwin.zig`, TigerBeetle's); our own
    additions in `io.zig` (`try_accept`, `run_once_for_ns`) compile for
    darwin and have never run on it.
  - The sidecar's process group (`supervisor.zig`, `pgid = 0`,
    `kill(-pgid)`): POSIX, unverified on macOS.
  - `kissly dev` watches by polling `stat` on macOS (inotify on
    Linux); `dev` reloading on a Mac has never run.
  - Clocks (`time.zig`): darwin path is TigerBeetle's.
  - Linux only, outside the macOS leg: `message_bus.zig`'s test IO
    (`MSG.DONTWAIT | MSG.NOSIGNAL`), `wal_recovery_fuzz.zig`
    (`/dev/full`, `std.os.linux.getpid`), `sidecar_limits_test.ts`
    (loads `${arch}-linux` only).
