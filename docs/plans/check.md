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
2. **Rules live in `rules.sql`, beside `schema.sql`.** A rule is a query
   that returns the rows that break it: SQL, so it is the same in every
   language and needs no library.
3. **`before.<table>` is that table as it was one commit before**, so a
   rule can speak of a step ("paid stays paid") and not only of a state.
4. **`check` fails when it no longer reaches something it used to
   reach.** The list of the statuses reached is committed with the
   project, so a new project does not fail on its first day.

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

## Order

- [x] **Do inferred inputs reach real bugs?** Yes, 2026-12-26, on the
      second try. See "What the test of the inputs found".
- [x] **Does the simulated server do what the production server does?**
      Yes, 2026-12-26, for one request at a time. See "What the
      comparison with production found".
- [ ] A harness that knows no project (`sim_sidecar_harness.zig` knows
      the shop), carried by the CLI.
- [ ] The first version: the driver, the framework's own findings, the
      report of what was reached, shortening, kept runs.
- [ ] `rules.sql`, then `before.`.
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
  eight shops, so `rules.sql` is not an extra.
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
