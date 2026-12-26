# Plan: `tiger-web check`, the application's own simulator

What a developer gets to test their business rules without writing test
code: the framework plays users against their handlers, and their rules
are SQL queries that must return no rows. Why it is owed:
`docs/internal/decision-correctness-tools.md`. Not built.

Designed 2026-12-25 in a session of its own, reviewed by TigerBeetle's
reader and by the architecture chat; both said build, with changes.

## The owner's rulings, 2026-12-26

1. **The command is `tiger-web check`**, apart from `build`, so that a
   build stays fast.
2. **Rules live in `rules.sql`, beside `schema.sql`** (later, not in the
   first version: below). A rule is a query
   that returns the rows that break it: SQL, so it is the same in every
   language and needs no library.
3. **`before.<table>` is that table as it was one commit before**, so a
   rule can speak of a step ("paid stays paid") and not only of a state.
4. **`check` fails when it no longer reaches something it used to
   reach.** The list of the statuses reached is committed with the
   project, so a new project does not fail on its first day.
5. **Users get round-the-clock runs**: `check` can keep going with new
   seeds until it is stopped, keeping each failing run it finds. The same
   tool, not a second one. How it is asked for is not ruled. (The
   framework's own round-the-clock fuzzing stays deferred.)

```sql
-- rule: paid stays paid
SELECT a.id FROM before.orders b JOIN orders a USING (id)
WHERE b.payment_status = 'paid' AND a.payment_status != 'paid';
```

## The design the reviews left

- The simulated server, with the project's real handlers behind it on
  the pipes `replay` uses. A seed repeats the run. Workers do not run:
  the driver decides how each one ends, and when.
- Inputs are inferred: the build's operations and statuses, requests
  recorded under `dev`, and changes to them by their JSON structure. Ids
  created in a run are used again in it. Recorded requests are never
  committed by the tool: they may hold personal data.
- A failing run is shortened in the first version, and kept as steps and
  decisions, not as a seed.
- The report says what was not reached and which rules never had a row
  to look at. A pass means that nothing broke in what was tried.
- A run ends quietly: the faults stop, workers and crons finish, and
  what is stuck then is a finding. Some runs that pass are run twice.
- Rules run in `check` only, never in a production server.

Left out for now: a table of the workers' runs for rules to read
(`check_runs`), a check of who owns a row, a ban on ids of all zeros.

## Whose the business rules are

The owner, 2026-12-26: an application's business logic is not the
framework's. The framework gives correctness primitives, and developers
compose them inside their own business rules:

- `assert` in a handler: what must be true here.
- `CHECK`, `UNIQUE`, `REFERENCES` in the schema: what a row may be.
- `.expectRows(n)`: how many rows a write changes.
- Statuses, every one of which has an answer: the build holds it.

They stand in the handlers and the schema, in production too. `check`
adds no rule of its own to them. It sends the requests, crashes and
retries nobody thought of until one of them fires, then shows the
shortest way there. It never knows what a rule means.

So a rule sees tables only. A table with the request in it (`step`) and
rules for the end of a run were proposed and dropped: a rule about what
one action should do is that handler written twice, and its place is an
`assert` in the handler.

**`rules.sql` and `before.` are not in the first version** (the owner,
2026-12-26). They wait until a real application has a rule none of the
primitives can hold (a total across rows, a step from one state to
another). Rulings 2 and 3 say what they are when that day comes.

## `maybe`: what must be tried

The owner, 2026-12-26: planned, built with `check` and not before it.

```ts
// Someone buys the very last one.
maybe(product.inventory === quantity);
```

`assert` says what must hold; `maybe` says that both answers are normal,
and that both are to be tried. TigerBeetle has it as documentation ("maybe
one day we plug it into coverage"). SQLite's `testcase()` is the same
thing with the coverage: a condition its tests must see both true and
false, used 1,184 times, mostly at the edges of a comparison, and nothing
at all in a release.

- **It takes true or false, and never fails.** As with `assert`, any other
  value is refused, and it has no message: the line is the message.
- **In a live server it does nothing** but work out its condition. The
  live protocol does not change: only the loop that answers `check` over
  pipes tells what was seen, two bits for each `maybe`, however often it
  runs.
- **The build lists every `maybe`**, in helpers a handler imports too, so
  that one whose line never ran is reported. A project names one by its
  file and condition, not its line, which moves.
- **The report says one of three things**: never run, always true, always
  false.
- **It fails `check` by the same rule as a status** (ruling 4): only when
  something seen before is not seen any more. A new `maybe` never fails.
- **One function in each language**, under the same name.

Not added: `unreachable`, which is `assert(false)`; `ALWAYS` and `NEVER`
(SQLite) and `always` (Antithesis), which are `assert`.

To settle before it is built: `maybe` in a worker, which `check` does not
run; and whether the name misleads people who know `Maybe` as a type.

### Looked at elsewhere, and what we take

| From | What | Verdict |
|---|---|---|
| Antithesis, `sometimes` | Must be true once | `maybe`, which asks for both sides |
| FoundationDB, `CODE_PROBE` | The same, counted over many runs | Count over all runs of a `check`, not one |
| FoundationDB, `BUGGIFY` | The code itself asks for trouble at a place | Not a word for developers: `check` makes the trouble, at the places the framework knows |
| Antithesis numeric assertions, Hypothesis `target` | Steers the search toward an edge | Later, and with no new word: `check` can read both sides of a `maybe` that compares two numbers |
| Hypothesis, `assume` | Throws a case away | No: a handler answers every request |
| Eiffel and SPARK, postconditions | What holds after a function | Not now: explored as the after-write check (`decision-application-rules.md`) |
| SQLite, mutation testing | Breaks the code to see whether the tests notice | Later, a tool and not a word: break a handler, and say whether any `assert` or constraint fired |

## Order

- [x] **Do inferred inputs reach real bugs?** Yes, 2026-12-26, on the
      second try. See "What the test of the inputs found".
- [x] **Does the simulated server do what the production server does?**
      Yes, 2026-12-26, for one request at a time. See "What the
      comparison with production found".
- [ ] A harness that knows no project (`sim_sidecar_harness.zig` knows
      the shop), carried by the CLI.
- [ ] Written tests (`action-tests.md`).
- [ ] The first version: the driver, the framework's own findings, the
      report of what was reached, shortening, kept runs.
- [ ] `maybe`.
- [ ] Runs that keep going until stopped.
- [ ] Workers' ends, a crash and the request sent again, the quiet end.

## What the test of the inputs found

The shop's real server, 10,000 requests a run, ten seeds a bug. A bug
counts as reached when at least 8 of the 10 seeds reach it.

The first generator failed: of four old bugs it reached one. The second
was tuned on those four, frozen, and then tried on eight new bugs that
another agent had chosen and planted without showing them. The rule was
fixed beforehand: inputs stay inferred if they reach six of the eight.

| Generator | New bugs reached | Requests that commit |
|---|---|---|
| Inferred | 8 of 8 | 36% |
| Declared (66 lines for 25 actions) | 7 of 8 | 35% |
| The first one | 3 of 8 | 8% |

So inputs are inferred, and a developer declares nothing. What the first
version keeps, by what was lost without it:

- **Which table an id belongs to, learned from the database.** Without
  it one bug is never reached and half as many requests commit.
- **Runs of 200 requests**, each with its own choice of actions and
  weights. In one long run every bug is reached by 8 seeds or fewer.
- **Acting again on what was just touched**: much the same, but one bug took
  eight times as many requests without it.

What it also says:

- **The failure page noticed none of the eight.** Every one was a wrong
  answer that looked right. Without rules `check` would have passed all
  eight shops, so what finds such a bug is an `assert`
  or a constraint the developer wrote.
- The weakest was a transfer from a product to itself: 8 seeds of 10,
  the last after 9,741 requests. A short run can miss such a bug.

What it does not show:

- The recorded requests held a success for every action. An action nobody
  recorded has no body to start from; a poor recording was not tried, and
  the report must name such actions.
- One small shop, whose fields are named as its columns are.
- No bug that needs a worker to fail, a crash, or two requests at once.

## What the comparison with production found

`zig build test-production` (`src/sim_production.zig`, before
`test-project`'s own tests) sends one sequence to the example's real
server and to the simulated one, with the same handlers behind both, and
compares every response, every CALL and its answer, the log and the
whole database, byte for byte. Nothing differed: not in the committed
sequence, and not in the 10,000 requests the test of the inputs
recorded, in 50 runs of 200.

What `check` can take from it:

- `src/sim_production_simulated.zig` is a harness that names no shop:
  the simulated server with a project's own handlers on the pipes. Its
  cost is one trip through a pipe for each CALL.
- Two things are the driver's to give, or a run does not repeat: the
  clock, and the state of the server's random source.

What it does not show, because each step waits for the one before it to
be done:

- Two requests at once, and a worker that ends while another request
  runs. The simulation chooses that order; production's is the
  machine's, so there is nothing to compare it with byte for byte.
- A page kept open (live updates), a handler or a worker past its time,
  a request process that dies, and a server that stops with work left.
  The simulation's own tests cover these.
- That the server is right. Both sides run the same server and the same
  handlers, so a mistake in either is the same on both: finding those is
  what the developers' own asserts and constraints are for, once `check`
  makes them fire.

## Beside it

- **Written tests** come first, on the same simulated server and with the
  same steps: `action-tests.md` (the owner, 2026-12-26).
- **A refusal that says why** needs nothing new (the owner, 2026-12-26).
  A route returns null only for a request no page of the project sends.
  What a person typed is judged in the handle, by a function of the
  application's that returns a message for each field; the handle answers
  a status, and the render calls the function again and shows the
  messages. The example shop checked in the route, and is to be changed.
  In development, the answer to a request that every route turned away
  names the action and says so.
- **Forms that work without JavaScript** are not in MVP 2.0 (the owner,
  2026-12-26).
