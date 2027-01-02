# Roadmap: everything open, in order

**This is the one list.** What is open, who asked for it, and where it is worked out.
Where another page gives another order, this one holds. (Owner, 2027-01-01: one
roadmap in place of the old ones.)

The goal: someone else runs Kissly on their own computer, with tools that show their
application is right. Why: `../internal/mission.md`.

How to read it:

- **Asked**: who asked for it or approved it, and when. "Ours" means we found or
  proposed it and nobody ruled on it. "No record" means no page says who.
- **Now**: *designed* (written down, nothing built), *part built*, *not designed*. *Not
  checked* means a page calls it open and the code was not looked at.
- When something lands, its line goes from here and into `CHANGELOG.md`. What was
  decided on the way goes to `../internal/`.

## The order

**Ruled by the owner, 2027-01-01.** Each waits for the one above.

1. **Rust**: pages, actions, workers, crons and check landed 2027-01-01 (#285). Left: packed
   files, and the kit's two rules it does not meet (`packages/kit/reports/rust.txt`). Then the
   site's `/` sends to Rust (`multi-language-adapters.md`, `languages-and-addresses.md`).
2. **The foundation for plugins, for applications in Zig only** (`plugins-in-zig.md`).
   A Zig plugin in a TypeScript application needs several languages in one project, and
   that is on hold.
3. **What could cost a user money, data or access** (owner, 2027-01-01: "Yes reprioritize").
   Before Blood and before the first outside person:
   1. A sign-out ends the sign-in, for a copied cookie too, and a sign-in says how long
      it lasts (`sign-out.md`). **Not to be started yet** (owner, the same day: "Don't
      start the cookie, just make sure it's in the to-do").
   2. A query that does not end is stopped. Today everybody waits behind it
      (`database-guarantees.md`, step 6).
   3. The example shop's sign-in is safe to copy: it sends its mail, and a stranger
      cannot lock an owner out (`plugins.md`).
   4. In Zig, a query that failed is never read as "not found" (being looked up).
4. **Blood** (`languages-and-addresses.md`). Before, it was to be Blood or Rattle, both
   tried and one chosen. The build's rules are written once before it (`todo.md`).

**Before anybody takes real payments** (owner, the same day), whenever that is: "saved"
survives a power cut (`when-a-save-is-saved.md`), and no worker is lost
(`workers-places-and-lost-work.md`).

**Before it is announced as open source** (owner, the same day): the tests, the cloud parts, the
CLI and the plans are hidden, and the history is rewritten (`todo.md`, "Kissly open source ready").

Beside them, at the same time: **clear errors** (`errors.md`), and **an address for each
language** (`languages-and-addresses.md`).

On hold: **many languages in one project**. Designed and ruled, not to be started
(`many-languages.md`).

**Not ruled: how this stands to the first outside person.** The order before
(2026-12-29 to 31) was: a person first, planned from 19 January, then the other
languages, then plugins. Of 2026-12-25 there is the opposite ruling: the adapters come
before someone else runs it. Today's ruling does not say which holds. What has to be
ready for that person is the next section, whichever it is.

### Why in this order

- **A person comes before the hardening** (owner, 2026-12-29). No large new syntax is
  left that would change what they write. What they tell us is wanted early.
- **Nothing is cut when it runs late.** The person comes later.
- **What an experiment finds is mended before the next one starts** (owner, 2026-12-27).
- **Languages came after the experiments** (owner, 2026-12-27), as an experiment may change
  the syntax, and each change has to be made in every language. The newer order takes
  that cost.
- **The bridge's checksum, the benchmark, Zig, then plugins** (owner, 2026-12-30): plugins
  are written in Zig, and so rest on the three before. Those three are in.

## Before the first outside person

The owner decides when 0.1.0 is released, and who the person is.

| What | Asked | Now | Page |
|---|---|---|---|
| **The errors somebody new meets first** say what to do | owner, 2026-12-27 | part built; being worked on | errors.md |
| **Brand-new machines, a second round**, with nothing asked of us | owner, 2026-12-28 | part built | fresh-machines.md |
| **Experiment 2**: a new agent builds a new application, repair jobs with photos, card payments and a slow service, from the guide alone. Is Kissly under 10% of the effort? It starts as a sketch and then goes up a level: what did the speed save, and what did going up cost? | owner, 2026-12-27 | designed | `../internal/decision-grading-tools.md` |
| **We measure Kissly at every change**: a whole TypeScript application, the steps of a save | owner, 2026-12-30 | part built (the bridge) | measuring.md |
| **Your own program as `kissly NAME`** | owner, 2026-12-30 | designed | "A program beside `kissly`", below |
| **Send us a problem report, by hand** | owner, 2026-12-28 | designed | problem-reports.md |
| **0.1.0**, and a way to install it | owner, 2026-12-28 | prepared | versions.md, `../internal/decision-install.md` |
| **What 0.1.0 promises not to change** | owner, 2026-12-28 | not settled | versions.md |
| **Our documents in order**: the plans, this page being a part; `todo.md` one line for each item; each decision begins with what was decided, and an index names them all; what is still true of `architecture.md` and `framework-design.md` moves, and they go | owner, 2026-12-31 | part done | |
| **A shorter file for agents who work on Kissly** | owner, 2026-12-28 | not checked | our-own-practice.md |
| **Old applications are our tests**, and a newcomer tries each release | owner, 2026-12-28 | not begun | our-own-practice.md |
| **A stranger attacks each large change**; no test that passes by luck | owner, 2026-12-28 | begun | our-own-practice.md |
| **The lifecycles are named for who writes an application**: `route`, `read`, `decide`, `render`; `worker` and `cron` stay. In one change with the word "lifecycle" | owner, 2027-01-01 | ruled, not begun | todo.md, "Lifecycle, not phase" |
| **The live element**: settle it, or say to that person that it is not settled | ours | designed, parked | live-element.md |

## Open

### Languages

| What a user gets | Asked | Now | Page |
|---|---|---|---|
| Zig made official: the kit's benchmark rule met, an application that uses everything, the message rules tested | owner, 2026-12-30 | part built: a whole project in Zig works (#256) | adapter-kit.md |
| In Zig: a stand-in clock for workers in `check`, packed files there, a live page drawn by a Zig action inside the server, a worker's named action in Zig inside the server | ours | not built | `../guide/zig.md`, todo.md |
| The kit that proves a new language: an application that uses everything, rules for messages, a run through the language's own loop | owner, 2026-12-30 | part built | adapter-kit.md |
| A new language needs less code: reading a request is shared. Measured alone first; slower means it is not done. At most one call into the core to take a request and one to answer | owner, 2026-12-31 | designed | todo.md, "Sidecars" |
| What each language works out again is written once, on Kissly's side: the build's rules, replay, the fingerprint. Before the language after Rust | owner, 2027-01-01 | begun: the rules on SQL (#268) | todo.md, "Written again for each language" |
| One reader of SQL, the database's own, for every language | owner, 2026-12-27 | designed | database-guarantees.md, 5b |
| The shared library is compiled on your machine; memory and socket have names nobody can guess | owner, 2026-12-30 | designed | sidecar-core.md, step 8 |
| The Zig example is written as users write Zig | ours | designed | sidecar-core.md, step 9 |
| Docs for each language, every code block built and run by our checks | owner, 2027-01-01 | not built | todo.md, "Docs for each language" |
| Four written contracts, then other languages in the browser | owner, 2026-12-27 and 28 | begun | "The four contracts", below |

### Plugins

After the foundation. The list of plugins wanted is in `plugins.md`, "The plugins we want".

| What a user gets | Asked | Now | Page |
|---|---|---|---|
| A Zig plugin inside a TypeScript application | owner, 2026-12-29 | designed; waits for many languages | plugins-in-zig.md |
| Sign-in with a mailed code, the first official one. The shop's own sign-in is mended before: it sends no mail, and a stranger can lock an owner out | owner, 2026-12-29 | designed | plugins.md |
| Sign-in with a passkey and with Google, with nothing changed in Kissly: the proof that `signIn` is enough | owner, 2026-12-31 | not designed | plugins.md; `../internal/experiments.md`, 13 |
| Checkout on Stripe's own page | owner, 2026-12-31 | designed | plugins.md |
| A health page; a code tree; "live" | owner, 2027-01-01 | not designed | plugins.md, code-map.md |
| A list of an official plugin's known faults, by version | owner, 2026-12-29 | designed | plugins.md |

### What a developer writes

| What a user gets | Asked | Now | Page |
|---|---|---|---|
| `// writes:`, an action owns columns and the build refuses another writer. Later, a team owns tables | owner, 2026-04 and 2026-12-11 | designed, nothing in the code | draft_handle-write-ownership.md |
| A prefetch decides from the request which query it runs, over two trips | owner, 2026-12-07 | designed; the build refuses it | todo.md, "Approved, not built" |
| What Kissly owes an application that sends mail, as every one does | owner, 2027-01-01 | not designed | todo.md |
| A worker that runs during a test: a mark on it, or a worker for tests only | owner, 2027-01-01 | not designed | todo.md |
| Your own page when something fails | no record ("wanted later") | not designed | todo.md |
| `maybe`: this is sometimes true, and that is fine | owner, 2026-12-26 | designed | check.md |
| Rules over all rows, and about a change (`rules.sql`) | owner, 2026-12-26 | designed; waits for a case | check.md |
| `// signed` and `// http` for calls from another service | owner, 2026-12-26; put off 2026-12-27 until a service that cannot be asked | designed | webhooks.md |
| An action printed as a plain HTTP request for `curl` | owner, 2026-12-27 | name not ruled | mvp-2.md, "Ruled, not built" |
| A live page that can never update is told to you by the build | ours, 2026-12-25 | not built | todo.md, "Two places built ahead of need" |
| A live page ends when its reader's session or access ends | owner, 2026-12 (piece 12) | part built | syntax-audit.md |
| What the syntax audit still owes | owner, 2026-12 | part built | syntax-audit.md, each "Owed" |
| The calls a page makes are tidied, and the build's check of selectors, perhaps, taken out | owner, 2026-12-24 | not designed | todo.md, "Two places built ahead of need" |
| One word, "lifecycle", in place of "phase", in one change when no branch is open | owner, 2026-12-31 | not built | todo.md |
| A mark for a part of a page that an update leaves alone. The engine has one (`data-ignore-morph`) and the guide does not name it | owner's notes; kept 2026-12-29 | waits for an application | ideas-kept-and-dropped.md |
| `pack.info`: a stored file's size and kind | kept by the owner, 2026-12-29 | waits for an application | ideas-kept-and-dropped.md |

### `check` and tests

| What a user gets | Asked | Now | Page |
|---|---|---|---|
| Random requests that go further: sent by people who may do the thing, at the moments the rows hold, staying with a row just made | accepted 2026-12-28 | designed, measured: 5 of 16 planted mistakes, where today finds 4, but by most seeds | random-requests.md |
| Random runs that begin from kept rows | ours | not built | `../internal/decision-test-format.md` |
| `check` goes on until you stop it | owner, 2026-12-26 | how to ask for it is not ruled | check.md |
| A worker's own code: where it may send, its steps, answers kept from real services | owner, 2026-12-29 | part built (`workers.txt`); the words are the owner's | worker-code-tests.md |
| `check` follows every link and names the dead ones; a page whose script fails is reported | kept by the owner, 2026-12-29 | designed; before experiment 3 | page-tests.md, part 5 |
| The rule breaker: leaves out each condition and names those no test noticed. It would name 12 of 36 faults | kept by the owner, 2026-12-29 | designed; the cheapest part only | help-with-change.md, 3 |
| Each business rule and instruction says whether AI or a person wrote it, whether a person has reviewed and approved it, and who asked for it, back to their prompt | owner, 2027-01-02 | not designed | todo.md, "Who wrote a rule, and who approved it" |
| A random step that is not in `audit.txt` fails | owner, 2026-12-27 | designed | check.md |
| `kissly pack verify`: the rows compared with the files kept | owner, 2026-12-28 | designed; before experiment 4 | files-for-good.md, step 4 |
| `check` tries the DEL character | ours, 2026-12-31 | not built | todo.md |
| A test for a worker that is lost | ours | waits for workers as rows | our-gaps.md |
| Load tests made from the tests you have | ours | not designed | developer-primitives.md |
| Eight ideas for help with change, ranked. First: a worker in flight when its reason goes; sides of an `OR` no test took | ours, 2026-12-29 | proposed | help-with-change.md |

### Errors

| What a user gets | Asked | Now | Page |
|---|---|---|---|
| Each error's name is raised in a test; failures found by others come back as better errors; someone breaks a site and mends it with the guide alone | owner, 2026-12-27 | not built | errors.md, steps 4 to 6 |
| `kissly` says at the start all that is missing: a key, a program | accepted 2026-12-28 | designed; a start says four of its needs at once | start-checks.md |
| "File not found" says which file; the same script twice on a page does not lose a row in silence; `--help` after a server command answers | ours | not checked | todo.md |
| A page that reads or sets a name nobody declared is refused. A call of one is refused already | ours, 2026-12-27 | part built | mvp-2.md, errors.md |
| Errors in the editor as you type | owner, 2026-12-30: some day, **not a priority** | outlined | editor-help.md |

### Guide and site

| What a user gets | Asked | Now | Page |
|---|---|---|---|
| The last guide sections, one set of pages about workers, and a new agent tries the first page | owner, 2026-12-28 | part built | guide-sections.md, steps 5 to 8 |
| Two more recipes: forms, lists | no record | not built | |
| The privacy recipes: delete a person, and three more proposed | owner, 2027-01-01 | not designed | todo.md |
| The cron page shows one row for each run | ours | not checked | todo.md |
| Speed figures measured again, with the scripts to repeat them | owner, 2026-12-28 | not checked | measuring.md, mvp-2.md |
| The paper on DOTS. First the others are read properly (Convex, SpacetimeDB, Temporal, Restate, DBOS, VoltDB): the claim is "our engine, this combination", never "the first deterministic engine" | owner, 2026-12-28 | first draft; finished after the experiments | `../internal/dots.md` |
| The essays: two corrections | owner, 2026-12-24 | not checked | todo.md |
| The page about how Kissly is tested | no record | part built | testing-page.md |
| An answer for outsiders: why Kissly is written with language models | owner, 2026-12-30 | not written | |

### The server's safety

| What a user gets | Asked | Now | Page |
|---|---|---|---|
| Each place where our commit is weaker than TigerBeetle's, looked at again. The five rows below are most of them | owner, 2027-01-01 | written down | todo.md, "The commit, beside TigerBeetle's" |
| **"Saved" means it survives a power cut.** Until then the last seconds can go; a killed server loses nothing | owner, 2026-12-28: after the first people, before anyone runs a business on it | designed, reviewed twice | when-a-save-is-saved.md |
| **One lasting copy**: the database, and no log that grows for ever. Sooner when a site nears a million saves a day | owner, 2026-12-29 | designed | one-durable-thing.md |
| **No worker is lost**: they are rows | owner, 2026-12-27 | designed | workers-places-and-lost-work.md |
| **Signing out ends the sign-in, also for a copied cookie**, and a sign-in says how long it lasts | owner, 2026-12-31 | designed, reviewed twice | sign-out.md |
| **A wrong answer on a live site can be played back**, not only a failure | owner, 2027-01-01 | the gap is written down | recent-requests.md |
| **One clear project, the same in every language**, that shows an adapter is correct and gives the docs their code | owner, 2027-01-01 | begun: the kit's app | todo.md, "Keeping adapters alive" |
| **Kissly compiles itself**, a step at a time: the rules once for every language, then a record of builds | owner, 2027-01-01 | begun: the build writes most files from facts, an application keeps them | self-hosted-compiler.md |
| **A save in `kissly dev` is seen in about a second**, whatever was changed | owner, 2027-01-01 | being tried | todo.md |
| A query that does not end is stopped | ours | designed; nothing stops one | database-guarantees.md, step 6 |
| No other program writes beside the server | owner, 2026-12-29 | an idea | "The only writer", below |
| `ON CONFLICT REPLACE` in a schema is refused | ours | not built | database-guarantees.md, step 5 |
| The rest of the 35 promises about the database, and a power cut tested under a save | owner, 2026-12-27 | part built: 14 held, 18 in part, 3 open | `../internal/database-guarantees.md` |
| SQL that reads the machine's time zone is refused | ours | part built | database-guarantees.md |
| A restored copy is noticed, and its work is not done twice | owner, 2026-12-07 | part built | todo.md, "Approved, not built" |
| Deleting a file that is already gone succeeds | ours | not checked | files-for-good.md |
| Less on the server's disk: older things in a bucket, fetched when wanted | owner, 2026-12-30 | inventory not made | todo.md, "What a server keeps on its disk" |
| A record of who changed what, on tables the developer names | owner, 2026-12-27 | not designed | |
| Seen and never explained: 337 requests that failed, a scanner that stopped, waits of seconds under attack, TypeScript at two speeds, a Firefox image | ours | not looked into | todo.md, mvp-2.md |

### Speed

| What a user gets | Asked | Now | Page |
|---|---|---|---|
| **A large application is served as fast as a small one.** Measured 2027-01-01: the last page of 900 actions gave 15,800 a second and gives 58,000 now, as at 50, since addresses are looked up. In TypeScript; Rust's SDK is next | ours, 2027-01-01 | started | todo.md, "A page late among the routes is slower" |
| Full speed on one processor: one experiment, check once and then sleep only when another program wants the processor | owner, 2026-12-31, after 4 January | designed; the small mend for one processor is built | one-core.md |
| Two processors, starting from TigerBeetle's code | owner, 2026-12-29 and 31 | started | one-core.md |
| An idle application uses almost no processor (3 to 4% now, in TypeScript) | ours, 2026-12-31 | designed | one-core.md |
| Live pages for 1,000 people (64 now) | owner, 2026-12-29; later, or sooner when somebody meets the limit | designed, measured | live-1000.md |
| A promise for speed: each change to the server is measured | no record | part built | measuring.md |
| TigerBeetle's new event loop, and Zig 0.16. Each alone, never with their fixes | owner, 2026-12-30: after the person | not designed | todo.md, "TigerBeetle: their larger new pieces" |

### Tools

| What a user gets | Asked | Now | Page |
|---|---|---|---|
| `status`: what the server is doing now, and a health address | owner, 2026-12-27 | designed | repl-and-status.md |
| Problem reports that send themselves, with consent and never anyone's data | owner, 2026-12-28 | outlined | problem-reports.md |
| A program or an agent can drive a site | the owner's goal, 2026-12-29; when is theirs to say | not designed | driven-by-code.md |
| How long each lifecycle and each query took, in the records | ours | not designed | mvp-2.md |
| Figures for each cron: when it last ran, how late, how many failures | owner (piece 11) | not designed | syntax-audit.md |
| A new version tried on a copy of real data | ours | decided by experiment 4 | "A crawl on real data", below |

### Our own practice

| What | Asked | Now | Page |
|---|---|---|---|
| Each promise has a deliberate break, run by a command | owner, 2026-12-28 | part built (the database's) | our-own-practice.md |
| The inputs that found a fault are kept and run again | owner, 2026-12-30 | not begun | our-own-practice.md |
| The scanner says where a language's code runs, and by what it is read, in two words: in one change when no branch is open | ours, 2027-01-01 | not built | todo.md, "Languages in the scanner" |
| The code says DOTS, in one change when no branch is open | owner, 2026-12-30 | not built (`src/dte`) | `../internal/decision-vocabulary.md` |
| The repository moves to an organization, for its merge queue | owner, 2026-12-31 | not begun | todo.md |
| Kissly tried on Windows (WSL 2) and on a Mac (a Linux machine inside it) | owner, 2026-12-25 | not done | `HANDOFF.md` |
| A whole application on ARM, before we say that ARM works | owner, 2026-12-31 | part built: our tests run there | todo.md |
| Our own tools written as Kissly applications | owner, 2026-12-31 | not begun | todo.md |

### Experiments and trials

How one runs and how it is read: `../internal/decision-grading-tools.md`. What each said:
`../internal/experiments.md`.

| What | Asked | Now |
|---|---|---|
| **Experiment 3**: the repair application of experiment 2, with the faults that survived. Does `check` find by itself what attackers found by hand? | owner, 2026-12-27 | after experiment 2 |
| **The Next.js comparison**, with experiment 3: the same brief on both, the same readers, speed under real use, and the same year of changes (mvp-2.md, "Speed under real use") | owner, 2026-12-28 | not designed |
| **The studio's booking site on both**, and an attacker on each (todo.md, "Case studies") | owner, 2026-12-31 | built and judged once, level; again from scratch later (owner, 2027-01-02) |
| **Experiment 4**: the owner's own application, on a real server. Before anyone puts a site online that matters | owner, 2026-12-27 | after experiment 3 |
| **Kissly as a small part of a larger application** | owner, 2026-12-31 | not begun; below |
| **The long test whose right answer comes from git**, and actions that cheat (todo.md) | owner, 2026-12-31 | not designed |
| Specialist agents compared again with one agent (specialist-agents.md) | owner, 2026-12-28 | part done |

## Far ahead

Wanted, and after everything above.

| What a user gets | Asked | Now | Page |
|---|---|---|---|
| Every request kept in a bucket and not on the server, with copies of the database: any past moment is brought back, and one request run again in it. First settled: a person who asks to be deleted, and data that must be private | owner, 2027-01-01 | an idea, saved | requests-in-a-bucket.md |
| One person is deleted from the past, in the copies and the kept requests too, while the site runs, and the rest can still be replayed. After the line above | owner, 2027-01-01 | an idea, saved | delete-from-history.md |
| Kissly as one service in a large company's system: what is missing, then a stress test | owner, 2027-01-02 | the list and a short test by 3 January, the rest later | todo.md, "Kissly as one service" |

## Small things

Found on the way. None has a place in the order; each is ours unless said.

- [ ] `dev`: a request that comes before the new version is ready gets the failure page;
  it could wait.
- [ ] `dev`: an answer to a form without an action has no engine script, so that page is
  not painted again.
- [ ] A live page's stream draws over an open dialog and over text edited in place. On
  shipped sites too.
- [ ] `flock` on btrfs and xfs was never tried (`../internal/decision-database.md`).
- [ ] A Zig handler's other limits are not held as its writes are
  (`../internal/decision-bounded-work.md`).
- [ ] The buffer for a two-trip request's queries could share the answer's buffer.
- [ ] A notice stays after a live part follows again (todo.md).
- [ ] A `.zig` file in `src/` with no action in it makes the build take a
  TypeScript project for a Zig one (todo.md, "Many languages in one project").
- [ ] Fuzzers for the three readers of program files taken from TigerBeetle that nothing
  runs (todo.md, item 19).

## Questions for the owner

Syntax and words:

- What an `assert` at a worker's end is in a test
  (`../internal/decision-test-format.md`).
- Another word for `operation_failed` (`../internal/decision-worker-api.md`).
- What an empty id means: a record of a failure today, where any other bad id is declined
  (adapter-kit.md, "A route's id").
- When a `[handle]` may be left out in Zig. TypeScript writes it always since #250. Until
  ruled, all four are written in both.
- When the process for Zig actions starts. Proposed: only when there is one (plugins.md).
- How `check` is asked to go on until it is stopped.
- Should `"\x3c"` written in a page's script be let through again? Must an
  asset's path stay a whole literal? (Both from `HANDOFF.md`.)
- Two live parts, one in the other: the first to draw keeps its element. Should the build
  refuse it?
- Minify the browser engine in the build (124 KB, 36 KB compressed)?
- The leading dot of an annotation's name was never ruled on (syntax-audit.md, piece 1).

What Kissly does:

- A command that erases the files no row names, for whoever runs a site
  (files-for-good.md, step 4).
- Uploads over 16 MiB (files-for-good.md, step 7).
- Streams in tabs that nobody looks at (live-1000.md).
- Should the process be handed the folder of the shared memory, or check who answers
  (sidecar-core.md, step 1)?
- Who gets the next free slot: no page says what the order between requests, workers'
  results, crons and live pages should be
  (`../internal/decision-what-belongs-in-server.md`).
- Three about pages that nobody answered (`../internal/decision-client-engine.md`, last
  section).

## Proposed, and nobody ruled

- `check` and `audit.txt`: a test whose code did not change is skipped
  (`../internal/ideas-from-blood.md`); a list cut off at its limit is said (count the false
  alarms first); a migration tried on real rows; an upgrade with work under way.
- **Answers in JSON**, for a phone's application or another program: the same action and
  the same tests, another form. Two ways were weighed in May 2026: a line on the render
  (`// format json`), or the request's `Accept` header. Neither was chosen.
- **Websockets**, for chat, editing together and games, where the page sends all the time.
  A live page covers what the server sends; few business applications need more.
- CSV and PDF, text search, a page for an unknown address, HTTP/2 and 3.
- A Docker image.
- Browser: Trusted Types, one table for the streams' rules, the engine tested against the
  real server (todo.md).
- Server: strict mode (`strict-mode.md`), a database over the network
  (`network-storage.md`), several saves written together (todo.md, 8), less memory for each
  request (todo.md).
- Plans never ruled on: `draft_windows-support.md`, `storage-split.md`,
  `storage-resilience.md`, `tb-alignment.md`, `vopr-analog-sketch.md`, `cfo-as-service.md`.
- The backlog at the end of `todo.md`.

## Parked by the owner

Not to be raised again until the owner does: escaping in `render`; types; forms without
JavaScript; the license; macOS; the README; our own fuzzing all day; a database without
SQL; the rest of the REPL (`../internal/decision-repl-paused.md`); requests 5 to 9 of the
year of changes; a list of the keys a
project needs (fresh-machines.md); #38, a worker's work through a machine failure (until writing to the disk
is cheaper); a reference made by the server for each save
(`../internal/decision-client-engine.md`).

## Refused

With the reasons, so that nothing is proposed again without something new to say:

- Checks: `../internal/decision-rejected-checks.md` (the crawl that presses buttons, a
  state's values, marked copies, `kissly touches`).
- Syntax and primitives: `../internal/decision-new-primitives.md` (`// input`, an action
  that runs when a row is ready, steps that make their own ids) and
  `ideas-kept-and-dropped.md`.
- Two versions of a site side by side, and a proxy of our own: `fresh-machines.md`.
- `migrate down` and `migrate generate`: `../internal/decision-database.md`.
- Saves in order: `../internal/decision-order-and-repeats.md`.
- Many requests in one message over the bridge: `../internal/decision-runtime-topology.md`.
- The log as the truth, and the handlers run again after a crash: `one-durable-thing.md`.
- **Live updates by row**, a live page that follows its rows and not their tables (owner,
  2026-12-30): a page can already follow one part alone, and a mistake would show old data
  with nothing said (`live-1000.md`, "Not planned").
- All of it in one table, with what was tried: `../internal/experiments.md`.

## Details that have no page of their own

### A program beside `kissly`

`kissly NAME ...` starts the program `kissly-NAME`, with the rest of the line as it was
typed, when `NAME` is no command of Kissly's own: what git does. So a tool for one host is
its own program with its own releases, used as if it were part of Kissly, which knows
nothing about it. A few lines in `cli.zig`. To settle there: only programs on the `PATH`,
never one of the project's folder; a name with no program is refused as an unknown command
is now. The install script can fetch such a program with Kissly.

### The four contracts

Owner, 2026-12-28. Not a new adapter, but one place for what each side must keep, so that
Kissly stays right as it grows. Each is the same thing three times: a list of rules, the
tests that hold each, and a deliberate break that a test must catch. A rule with no test is
shown as open.

| Contract | What it lists | Now |
|---|---|---|
| The readers' | what the build must accept and refuse in code and SQL, one reader for each language (mvp-2.md, "The build's structure") | designed |
| The database's | the 35 promises, SQLite's part set apart | begun: `src/database_guarantees.zig` |
| The language's | how its process starts, answers and ends, and the bytes it sends | begun: the adapter kit |
| The browser's | an answer is whole; an older one never covers a newer; a value is never read as markup; and where the server still speaks browser (`../internal/decision-page-runner.md`) | the split is written, the list is not begun |

Not built, and meant to hold the browser's side until then: `tidy` keeps a list of the
server's files that know HTML or the browser. A file not on it may not begin to; the list
only shrinks. The rule meanwhile: the server sends what the page is to do, and the browser
decides nothing about the application.

Then the page's side is set apart, so that something other than our browser engine can be
driven by what the server sends. Which is not decided (owner, 2026-12-27).

### The only writer

Owner, 2026-12-29. No other program can write to a site's database while its server runs, so
that no change goes round the rules. The server takes SQLite's one write lock at its start
and keeps it. Others still read, and a backup works. Not on development data. It does not
stop a write while the server is off, or somebody who replaces the file. To be tried small
first, with saves measured before and after. Today a second server is refused, and another
program's write is noticed and not refused.

### A crawl on real data

Ours; decided by experiment 4. `check` runs on rows that are made up, and pages break on real
ones. Before an update, the new version opens every page on a copy of the site's data; and
an agent looks at one page, as one person, with no browser. It opens and follows links and
never presses a button, as one could charge a card. It is not the crawl that was refused. A
command comes only if experiment 4 shows pages that `check` called right, and its words go
to the owner first.

### Trial: Kissly as a small part of a much larger application

Owner, 2026-12-31. The large application is already there, in another language with its own
database and its own sign-in, and stays in charge. **The rule: Kissly is a small integration
beside it and never engulfs it.** No screen, table or sign-in moves into Kissly, and taking
Kissly out again leaves the large application working.

- **The trial**: an item arrives from the large application; a worker asks an AI for a draft
  answer; a person approves or rejects it on a live page; the result is written back.
- **What it must answer**: how an item gets in, and what happens when it comes twice; whose
  copy is right when both hold the same data; how a person already signed in there is known
  here; how little the large application has to change; what each side shows when the write
  back fails or its answer is lost. Our all-or-nothing save ends at our own database.
- **It fails if** the large application has to be rewritten, or its database handed over.
  What is missing is written down as a gap, and nothing is built before the trial shows the
  need.
