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

- [ ] **Do inferred inputs reach real bugs?** The shop's real server,
      four of its old bugs put back (one product twice in an order, items
      not checked, more than 10 items, any visitor reads any order),
      10,000 generated requests. Fewer than three reached: developers
      declare their inputs, and that is designed first.
- [ ] **Does the simulated server do what the production server does?**
      The same recorded requests through both, compared: answers, writes,
      dispatches, the final database.
- [ ] A harness that knows no project (`sim_sidecar_harness.zig` knows
      the shop), carried by the CLI.
- [ ] The first version: the driver, the framework's own findings, the
      report of what was reached, shortening, kept runs.
- [ ] `rules.sql`, then `before.`.
- [ ] Workers' ends, a crash and the request sent again, the quiet end.
