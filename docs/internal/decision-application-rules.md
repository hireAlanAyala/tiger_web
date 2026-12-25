# Decision: an application's own rules, as explored, and the verdict

**Date:** 2026-12-13. The owner asked for this to be documented as
explored, with this verdict. For users: `docs/guide/where-a-rule-goes.md`.

## The question

How are an application's own business rules kept on this framework?
"Stock is never below zero", "an order is charged once", "a paid order
is never marked unpaid", "only whoever placed an order sees it". The
framework already holds its own rules (limits, the mutation turn, the
log); this is about the rules of the shop a developer writes.

Where an option below does not name who proposed it, it was raised in
the analysis that produced this record, by the session that wrote it.

## What was explored

### 1. Constraints in the schema (CHECK, UNIQUE, NOT NULL, keys)

Proposed by the architecture chat ("lean on SQLite's own CHECK and
UNIQUE", `docs/plans/developer-primitives.md`) and by the TigerBeetle
review.

```sql
inventory INTEGER NOT NULL DEFAULT 0
    CONSTRAINT product_inventory_not_negative CHECK (inventory >= 0),
CREATE UNIQUE INDEX order_charge_once ON orders (charge_id) WHERE charge_id != '';
```

- **Buys:** the rule is enforced by the store, inside the write, for
  every writer: every handler, a completion, a cron, the `sqlite3` tool.
  A violation is an ordinary refusal: the operation's transaction is
  rolled back whole and recorded, and the server serves on. Nothing new
  to build: it was only made visible (below, "What was built").
- **Costs:** only rules about one row, or uniqueness, can be said.
  SQLite cannot add a constraint to a table it holds: a change is a
  table rebuilt (`examples/ecommerce-ts/migrations/`). Foreign keys
  were not enforced when this was written; they are since 2026-12-25
  (`decision-database.md`).

### 2. Assertions in a handler on its prefetched rows

From the TigerBeetle review.

```ts
assert(products.length <= items.length);
```

- **Buys:** any rule a handler can state about the rows it was given,
  in the code that relies on it. A failed assertion is the handler
  throwing: nothing applied, recorded with the line it failed at (it
  has no message), replayed with its stack. A handler cannot catch it
  away. Exists today (`assert` in `tigerweb-node`,
  `packages/ts/src/assert.ts`).
- **Costs:** it sees the rows as prefetch read them, before the
  handler's own writes, and nothing it did not prefetch. It is correct
  because one mutation runs at a time (`decision-mutation-turn.md`).

### 3. A per-handler check after its writes

A handler (or an annotation beside it) names a query run in its
transaction after its writes, and the transaction is refused if it
returns a row.

```ts
// after: SELECT id FROM products WHERE id = ?1 AND inventory < 0
```

- **Buys:** a handler can check the effect of its own writes, which an
  assertion on prefetched rows cannot see.
- **Costs:** a new annotation or API and a new phase in the pipeline; a
  check that names only what the author thought of, in the handler that
  already decided the write. A CHECK on the row says the same of every
  writer.

### 4. Commit-time invariants

First recommended by this session's own analysis and by the
architecture chat. A SQL query that must return no rows, declared
beside the schema; before a mutation commits, the server runs every
invariant that reads a table it wrote, and refuses the commit if one
returns a row. Each with a budget of SQLite execution steps, checked at
startup (each runs on the database as it is, within its budget), and
never skipped.

```sql
-- invariant: an order's total is the sum of its lines
SELECT o.id FROM orders o JOIN order_items i ON i.order_id = o.id
GROUP BY o.id HAVING o.total_cents != sum(i.line_total_cents);
```

- **Buys:** rules across rows and tables, held for every writer, with
  the same refusal as a constraint.
- **Costs:** a scan of tables on every commit in production, growing
  with the data unless every invariant is written to use an index; a
  budget that turns a large table into refused requests; a second
  source of truth beside the handlers; a rule language in all but name.
  **An independent review that was not told this answer rejected it**
  (the verdict, below).

### 5. Invariants checked only by a simulator

The invariants of 4, run only by a simulation of the application
(after each simulated commit), never in production.

- **Buys:** cross-row rules checked hard, at no production cost.
- **Costs:** the simulator does not exist (below); production refuses
  nothing; a rule held only in tests is not held against a bug that
  tests did not reach.

### 6. SQLite triggers

`CREATE TRIGGER ... BEFORE UPDATE ... SELECT RAISE(ABORT, '...')`, or a
trigger that writes a second table.

- **Buys:** rules across rows enforced by the store, for every writer.
- **Costs:** hidden control flow: a write does more than its SQL says,
  and a reader of the handler, its record or its replay does not see
  it. The owner: "I find triggers to be an anti pattern for dbs. I like
  explicit checks better." Left out of the framework, the example and
  the guide.

### 7. Framework write primitives that make a rule hold by construction

A write the framework provides whose shape keeps a rule: a transfer
that moves a quantity between two rows (the sum cannot change), a
guarded status change that must change exactly one row
(`db.execute(...).expectRows(1)`, from the architecture chat), declared
status transitions (refused by both earlier reviews).

- **Buys:** global properties that hold whatever the handler computes,
  as TigerBeetle's transfers do.
- **Costs:** new API per kind of rule, each a guess at what
  applications need before one exists; the example's guarded updates
  are right as written.

### 8. A model, or auditor, the developer writes

The developer writes a model of the application (TigerBeetle's
auditor, the README's "the auditor disagrees, you have a bug"), and a
test compares the database with it.

- **Buys:** the strongest check of business logic there is.
- **Costs:** a second implementation of the application, maintained by
  its developer; useful only with something that drives it (5, 9).

### 9. The application simulator

Phase 4 of `docs/plans/developer-primitives.md`, with the checks the
TigerBeetle review proposed that need nothing from the developer.
Recorded requests (the failure record's calls, `--failures-calls`)
replayed in seeded orders, with faults (sidecars that die, answers
late, crashes between commit and answer); a worker's outcome decided by
the driver (returned, failed, no answer, twice, late);
framework-owned checks (no request reaches the failure page, generated
strings never appear raw, unordered rows reversed, two identities);
later, developer generators of requests and expectations of responses.
"Replay by a hash": one hash names the whole experiment (the
recordings, the seed, the handlers' fingerprint), so a failure is run
again by that hash.

- **Buys:** the only option that finds business rules nobody wrote
  down, through orders and faults nobody tried by hand.
- **Costs:** the largest piece of work in the plan; it rests on
  determinism, the record and replay (built 2026-12-12) and is not
  begun.

## What was built (2026-12-13)

Only what makes option 1 visible and safe; no new API.

- A refused write's record and log line carry SQLite's message, which
  write it was and its SQL, within the record's failure text (1,024
  bytes): `CHECK constraint failed: product_inventory_not_negative, in
  write 1: UPDATE products SET inventory = inventory - ?2 ...`
  (`Storage.write_failure`). Before, the record said only
  `write_failed`, with no text.
- A write whose conflict clause is ROLLBACK (`UPDATE OR ROLLBACK`, or
  `ON CONFLICT ROLLBACK` in a schema) ends SQLite's transaction itself;
  the server's rollback then asserted a transaction was open and the
  server crashed. It now finds the transaction already ended
  (`Storage.raw_rolled_back`).
- The example states its rules in its schema, writes stock relative
  (`SET inventory = inventory - ?2`), and keeps its explicit statuses.

## The verdict (2026-12-13)

- **State rules in the data, and refuse a violation as an ordinary
  result.** A rule about one row or about uniqueness is a constraint;
  a violation rolls the operation back and is recorded, and the server
  serves on.
- **Assertions for what a handler expects** of the rows it was given.
- **Build nothing new in the framework until a real application shows
  the need.** Options 3, 4, 5, 7, 8 and 9 are not built.
- **Never checks that scan tables after every commit in production.**
- **Never a rule language.**
- **Never a crash over a broken business rule.** It is an operating
  error, refused; a crash is for the framework's own invariants.
- **Triggers are left out** as hidden control flow.

### The reasoning, from TigerBeetle

The independent review that was not told the commit-time answer
reasoned from what TigerBeetle does:

- It enforces a small, fixed set of rules inside the write: an
  account's flag, `debits_must_not_exceed_credits`
  (`tigerbeetle/docs/reference/account.md`), checked as each transfer
  is applied.
- A violation is a result code, never a crash: the transfer is "not
  created", answered `exceeds_credits`
  (`tigerbeetle/docs/reference/requests/create_transfers.md`).
- Global properties hold by construction, not by checking: "every
  debit has an equal and opposite credit"
  (`tigerbeetle/docs/concepts/debit-credit.md`), so nothing scans for
  it.
- Everything else is a recipe, with its gap stated: a balance's upper
  and lower bound "must be enforced per-transfer -- it is possible to
  exceed the limit simply by not enforcing it for a particular
  transfer" (`tigerbeetle/docs/coding/recipes/balance-bounds.md`).
- It does not build what it cannot do right: "We may lack crucial
  features, but what we have meets our design goals"
  (`tigerbeetle/docs/TIGER_STYLE.md`).

TigerBeetle rejects read, compute, write-back; the example now writes
its stock relative for the same reason, though the mutation turn makes
both correct today.

## The owner's words

- "For web servers we can provide guard rails but sometimes we teeter
  on impractical"
- "I find triggers to be an anti pattern for dbs. I like explicit
  checks better."
- The owner asked for this to be documented as explored, with this
  verdict.

Nothing else here is the owner's decision.

## What would reopen each

| Option | Reopened by |
|---|---|
| 1. Constraints | Already the answer. Foreign keys enforced: an application whose bug a missing parent row caused, which a prefetch check could not catch |
| 2. Assertions | Already the answer |
| 3. After-write check | A real application's bug in the effect of a handler's own writes that neither a constraint nor an assertion on its rows could have caught |
| 4. Commit-time invariants | A real application broken by a cross-row rule that a constraint, an assertion or relative writes could not have held, and a measurement that the check fits a commit at that application's size |
| 5. Simulator-only invariants | The simulator (9) existing |
| 6. Triggers | Not reopened: the owner's view |
| 7. Write primitives | The same kind of rule going wrong in more than one real application, written by hand each time |
| 8. A developer's model | The simulator (9) existing, to drive it |
| 9. The simulator | Its turn in the plan (phase 4), or a real application's bug that only an order of requests or a fault would have shown |
