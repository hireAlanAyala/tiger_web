# What this project found in Kissly, and in itself

Each finding says where the guide was no help, and what showed it
("Exposed by"). In doubt, it was not Kissly.

## Kissly, and its guide

1. **A body that fits can still be too much.** A request of 16,000 raw bytes
   fits a `body_max` of 16,384. The route's data is then counted as JSON, with
   its quotes and line ends escaped, against the same limit, and the request
   fails at its route. `docs/guide/zig.md:126` ("The request's body") and
   `docs/guide/reference-limits.md:21` name the limit of the body and not
   that of the data; `docs/guide/build-dev-deploy.md:60` says "and of the data
   a `route` returns" and not that it is counted as JSON. So a piece is sent as
   base64, 12,000 bytes at a time.
   Exposed by: reading Kissly's code.
2. **Text that is cut at a fixed byte is no text.** A cut can fall inside a
   character, and a text parameter must be UTF-8. The guide does not say so, nor
   that bytes are given as `t.Blob`: no page names it. The column is a `BLOB`.
   Exposed by: reading Kissly's code.
3. **A test can send one JSON object and nothing else**
   (`docs/guide/testing.md:61`). A body of raw bytes, a JSON list, and a body
   that is no JSON at all are what other programs send, and no test can. So the
   names are sent as an object that holds a list, and no test shows what a
   malformed body gets.
   Exposed by: nothing of Kissly's (reading the guide).
4. **Nothing says where memory of more than a stack's size comes from.**
   `AGENTS.md:158` says "Memory is a buffer of a size you chose, in the
   function that needs it". The facts of one file are 200,000 bytes as text and
   more when read. `save_file` has an arena over `std.heap.page_allocator`,
   emptied when the action ends. Nothing refused it, and nothing says it is
   right.
   Exposed by: the shape of an action (decide: where does this live while I
   decide?).
5. **A list for `json_each` is JSON within JSON.** `name_files` reads a list
   of files and gives it to SQL as one text, so its data holds the same list
   again as a text, each quote escaped, against the limit of finding 1.
   Whoever sends has to leave room for that.
   Exposed by: the shape of an action (the route: what is the data?).

6. **Part of a statement is taken for a statement.** SQL put together of two
   texts with `++`, the second of which began with `SELECT`, was refused: "a
   [handle]'s SQL is not an INSERT" (`handle_sql_not_write`), at the second
   text. The whole was an `INSERT ... SELECT`. Where the line is broken decides
   whether it builds. A fault of Kissly's, to be mended for every project.
   Exposed by: the build refused it (`handle_sql_not_write`), wrongly.
7. **A text in a plain unit test is held to a page's rules.** `"a<b"`, an
   example of a bad path in a `test` block, was refused as markup cut inside a
   tag. The example is `"a>b"` now.
   Exposed by: the build refused it (`client_literal_ends_in_tag`), wrongly.
8. **`audit.txt` says less of a Zig project**: none of its asserts is listed
   (`docs/guide/zig.md`, "Not there yet", says so). Three searches by a
   primary key were `NOT KNOWN`, though there is none better: each query names
   a count as a table is named (`AS named`, `AS facts`), and the name was taken
   for a second table. `max(build)` was `reads all of builds`, and reads one
   row. Both mended on 2027-01-02.
   Exposed by: nothing of Kissly's (reading `audit.txt`).

## This project's design

9. **A wrong piece stays.** A piece of a text of several is kept under the
   whole text's hash before anybody can compare the two. Rows are never
   changed, so a wrong one stays there for good: facts under that hash are
   refused (`facts_differ`) at every later try. Mended on 2027-01-02: a piece
   is its build's alone, and a text counts once `check_text` has hashed it.
   Exposed by: the shape of an action (decide: what can I know of this piece
   now?).
10. **What a caller can cause is no assert.** The design had an assert that the
   lists, written again, are the bytes that came. A caller chooses where the
   lists are cut. It is the status `facts_damaged`.
   Exposed by: nothing of Kissly's (its guide's rule, in `AGENTS.md:120`).
11. **A reading depends on where Zig runs**, which no column said. `zig` is now
   in both tables and in every query for a reading.
   Exposed by: nothing of Kissly's (the builder, reading the scanner again).
12. **The caller said which Kissly it was, and the app believed it.** The app
   knows that itself. It now says its own in its answer, and the caller
   compares. So no test holds a number that changes with each change of a
   reader.
   Exposed by: a reviewer (that it must be this one's), and writing its test.
13. **`show_build` has nothing to show yet.** No action seals a build tonight,
    so its `ok` is reached from rows written by hand (`tests/kept/`). Mended
    on 2027-01-02: `seal_build`.
    Exposed by: writing its test.

## Mistakes in this project's code

Counted also when small.

14. A helper of `save_file` gave the handle its status. The list of an
    action's statuses is read from its handle.
    Exposed by: the build refused it (`status_not_literal`).
15. `schema.sql` ended with a line of the page it was copied from.
    Exposed by: the build refused it (`migration_failed`).
16. Three tests said `NULL`, a text without quotes, and a number for a text.
    Exposed by: `kissly check` refused them (`value_form`), and for the last a
    test that failed.
17. A test said that a page hides a text no page shows, so it held nothing.
    Exposed by: `kissly check` refused it (`hides_unshown`).
18. The number of facts in each list was asked of a function that was never
    written.
    Exposed by: nothing of Kissly's (reading the code again).
19. The first `start_build` took any `made_by` above zero (number 12).
    Exposed by: a reviewer.
20. `save_file` refused facts with a plan and let in a query or a parameter,
    which were not a file's own either (a query under what its file asks,
    `asked`, now is).
    Exposed by: a reviewer (the list of invariants).
21. `save_file` asserted that the facts' pieces are parts 0 to n-1, and had
    only counted them. A piece says itself how many parts its text has, so
    part 1 can be there alone: one piece, one part asked, and the assert ended
    the program. It is `pieces_missing` now, and for the source's pieces too,
    where nothing asserted it and the wrong text was taken.
    (`pieces_from_first.test`)
    Exposed by: a reviewer. `kissly check`'s random requests do not find it:
    it needs two requests that agree on a hash.

22. Pieces can be right in number and in sum and still be cut wrongly: each
    request says for itself how long the whole text is, so a piece that is
    the last of a shorter text can stand in the middle of a longer one. Three
    pieces of 12,000, 1 and 12,000 bytes are as many, and as many bytes, as a
    text of 24,001 has. Each piece is held to its own length now, in
    `check_text` and in `save_file`. (`one_cut.test`, `pieces_from_first.test`)
    Exposed by: writing the assert (every piece but the last is 12,000 bytes)
    and asking which request could reach it.
23. `save_file` kept facts that no build could be made of: a query with no
    name for its answer, or a handle that asks as a prefetch does. Each fact is
    right alone and stands under one it may stand under, which is all that was
    asked. What makes a build's files of them counts on more, and would have
    ended the program at the seal, with the file long since saved. All it
    counts on is one function now (`takeable` in `compile_take.zig`), asked
    where the facts come in. (`list_unmade.test`)
    Exposed by: the builder's reading, while moving the code the seal will run.
    The good list of `asked_kept.test` was such a list itself: it was written
    by hand, and passed for one a reader makes until the function refused it.
24. `save_file` said `facts_differ` of two things: a piece of the facts' text
    that changed on the way, which the next build mends, and facts that are
    not the scanner's, which none does. Whoever sends stopped for both. The
    first is `text_differs` now, as it is of a source. (`facts_differ.test`)
    Exposed by: a reviewer.
25. Facts that `save_file` takes, and lists that are made of them without a
    fault, can still be of a project no file can be written from: a route whose
    address does not begin with `/`, a worker that names 33 actions, an action
    in the server's own language with no render. Whoever wrote the file's text
    counted on the build's rules having refused those, and the seal runs none
    of them. Every such condition is in one function now (`emittable` in
    `compile_emit.zig`), and the seal says `not_emittable`.
    (`not_emittable.test`; `src/compile_files_test.zig` has each by itself)
    Exposed by: the builder's reading, when the code came to be run by an
    action.
26. Three actions can make a project file too long to keep. Its tables have a
    line for every number up to the highest, used or not, so a project whose
    newest action has the number 1,000 has 300,000 bytes of them. The seal says
    `too_large`, and the build outside takes such a project. (`seal_large.test`)
    Exposed by: working out a test for the limit of both files.
27. Four requests could stop the seal. A piece says itself how long its text
    is, so one more piece could be put beside a text that was checked, and the
    seal joined all of them and asserted the hash. It joins the ones that were
    checked now, and `put_piece` takes none beside them. 6,400 random requests
    had not put the four together. (`piece_beside.test`)
    Exposed by: a reviewer, reading.
28. What is right for a large file was asked of every file: five requests, one
    each to ask for the source, send it, have it hashed, send the facts and
    save. 900 small files were 4,508 requests. What fits is within the request
    that saves the file now, and nothing is asked that an answer before it has
    said: naming the files says which sources are there, and the seal which of
    its three texts are not. (`saved_at_once.test`, `held_said.test`)
    Exposed by: a test that counts the requests of a build.
29. A request that only its caller got wrong ended as a failure of the
    application. What a body leaves out is written in the data its route gives
    on, and a list given on as text has a stroke before each quote: a body just
    under 16,384 bytes was data over it. The two routes count it now, and
    decline. (`limits.zig`, "data: as long as a body may be")
    Exposed by: `kissly check`'s random requests, in two runs of code broken on
    purpose elsewhere. The same seed had not met it in the code as it was.

Until the 29th, `kissly check`'s 6,400 random requests had found nothing.
Running it by hand (a file of 35,200 bytes in three pieces, and one of 128,000
with 198,186 bytes of facts) found nothing either.
