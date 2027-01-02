# What was missing or awkward in our tools while the compiler was built (owner, 2027-01-02)

Asked: "Use as many framework tools as fit. Report of any missing tools or awkwardness in all
agents". Seven agents wrote about ninety lines in one night. These would be met by any developer,
the ones more than one agent met first.

## Wrong: mend with the next batch for the SDKs

- [x] SQL put together of two texts with `++` is refused as no write when the second begins
  with SELECT (`handle_sql_not_write`). Four agents met it.
- [x] `"a<b"` in a plain Zig `test` block is refused as markup (`client_literal_ends_in_tag`).
- [x] `kissly dev` with a relative `KISSLY_CACHE` ends with a bare error and a stack.
- [ ] **A request just under the size limit can fail as if the application were at fault.** Kissly
  writes the fields a request left out into its data, and the data then passes the 16,384 bytes.
  The compiler counts them in its route and declines. Another application does not know to. The
  limit is to hold what Kissly adds too, or to be answered as a request that is too large.
- [ ] `kissly replay --all` says "skipped 0" when the server had dropped most of the calls (it
  keeps 8 a tick): a busy minute looks whole and is not.
- [ ] `assert`s of a Zig project are in no line of `audit.txt`.

## Missing: a developer has no way to do it

- [ ] **A test cannot use what an earlier step answered, nor a value it works out** (a hash,
  base64, a long text). Five agents wrote a script that writes the tests.
- [ ] **A test cannot send a body that is no JSON object**, which any caller can.
- [ ] **The random requests never use a value that an earlier request got**, so 6,400 of them did
  not reach two faults that a reviewer found by reading.
- [ ] **No test makes two calls at the same moment, or stops the server**: what is saved after a
  kill was shown with programs of our own.
- [ ] **Nothing shows that a test would fail if its rule were broken.** Each agent planted
  breaks with a script of its own. It is the strongest check they had.
- [ ] `kissly check` ends with 0 when it wrote `audit.txt` again, so a gate needs a second
  command to know that the kept one was stale.
- [ ] Nothing says when a cron last ran, or that it waits longer after failures.
- [ ] A page for "nothing was changed" after the actions' process died has no reference, so
  nothing joins it to a line of the log.
- [ ] `kissly dev` never says how long a save took, and the aim is about that.
- [ ] `kissly benchmark` knows actions and not a whole job of many requests, throws away what the
  program printed, and cannot hold two versions whose requests differ against each other.

## Is there one thing under several of these?

- [ ] Owner, 2027-01-02: "Are these complaints a potential new primtiives? First the whole point of
  actions is composition of actions and they're supposed to feel like piping in unix."
  Designed the same day. Advice: no new primitive in an action. In Unix the pipe is in the shell,
  and our only shell is the page: a caller that is a program has no place in `check`.
- [ ] **Kept input is printed as steps** (owner, 2027-01-02: "the right peimtiice having a way to use
  the terminal and CLI to send pieces of my saved server input straight into check"). `repl` reads
  steps from a pipe already, and a file of them is a test. Missing is what prints them:
  `kissly failures --steps | kissly repl empty`. OWNER: that word, and that it prints the answer
  each step got (advised: yes to both; a person still writes the rule the test is for).
- [ ] First for it: under `dev` no call is dropped (8 a tick are kept now), and the printer says how
  many are missing. A value the server made with `random` breaks a later step, loudly.
- [ ] OWNER asked: "Is history a better word?" Advised: yes. `kissly history | kissly repl empty`:
  `failures` is what went wrong, `history` all that came in, and it takes the place of
  `failures --calls`. On a live site, which keeps only failures, it says so and prints nothing.
  With the owner, the same day: `--from` and `--to`, each a time or a request's reference, both
  included; left out, they mean all. Each step is printed with its time and reference. It warns
  when a step uses an id that no printed step made. No search, no editing, no watching.
- [ ] Owner: "Imagine compositing this with our other tools. Then have a fable designer feel this out.
  Have it ready our primtiives essay and work on the cli tools design." Designed
  the same day (`cli-tools/` in the design folder). Seven commands: the six, and `history`.
  - OWNER: `history` as a seventh command (advised: yes).
  - OWNER: what it prints is one JSON object a line, the real calls, not steps ("we can have
    history files that are closer to" standard, "no dsl. Or use our real hsitory"). `play` and
    `attack -` read those lines; `play --steps` prints them as steps, with the answers, for a
    person who makes a test of them (advised: yes).
  - OWNER: a test may start from a kept history file (advised: yes).
  - Order: `dev` drops no call; `history`; `play` reads its lines; `play --steps`; `attack -`;
    a test that starts from a file; a line with the rows it read; `benchmark`.
- [ ] Set aside for it: `kissly check` runs a program that calls the application.
- [ ] OWNER: an action that names the next one from its handle waits, with `again` (advised): a cron
  over the rows that are owed does it, and it invites cutting one save in two.
- [ ] OWNER: a guide recipe: a whole is made in parts, each part is rows, one last small write makes
  it real.

## Awkward: a server run by something that is not us

- [ ] The server's lines carry no time, it writes no file with its process's number, and a clean stop
  ends with 143, as a kill does. systemd hides all three, and nothing else does.
- [ ] **A server that ended leaves its shared memory behind.** 3,050 files held 20.6 GB of this
  computer's memory on 2027-01-02, from our own tests: a server that is killed, or was started on
  port 0, leaves two files in `/dev/shm`. The next server on the same port takes them over, and
  nothing ever takes the others. Being designed.

## Tables that hold a value's type: `STRICT` (owner, 2027-01-02: "For strict ask the adviceds")

SQLite keeps the text `12 apples` in an INTEGER column and says nothing. With `STRICT` after the
table's `)` the save is refused and the action fails whole. Both advisers say yes. Both say that it
holds the kind of a value and not its sense: NULL, 2 as a boolean and `'1e3'` still get in.

- [ ] The templates and the examples write `STRICT`. Tables that exist stay as they are.
- [ ] The guide says it in a few lines of `rules.md`, beside `NOT NULL` and
  `CHECK (done IN (0, 1))`, with the six type names it takes (VARCHAR, DATETIME and BOOLEAN are
  not among them).
- [ ] The build says it, once, of a new table without `STRICT`, and does not refuse. The advisers
  differ: GPT says warn, TigerBeetle's reviewer says refuse and is not sure of it. No wrong type is
  among our 49 recorded faults, so a refusal has not earned its place.
- [ ] A migration that makes an old table `STRICT` can pass the build and stop on the live site,
  where a wrong value is. The build says so.
- [ ] Try that the failure's record names the table and the column.

## Our own gates

- [ ] `gates.sh --quick` says a line too long after minutes: `tidy` is to be first and alone.
  Every agent met it.
- [ ] No step compiles every program without running one: what only `test-project` or a filtered
  run leaves out is found an hour later.
- [ ] A failed test stands under thousands of expected warnings of others. Say the failures again
  at the end.
- [ ] `src/dte/server.zig` and `src/annotation_scanner.zig` are within a few kilobytes of the
  blob limit, so each change first moves code out. Divide them once, on purpose.
