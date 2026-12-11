# Handler API Decisions

## db.execute over writes array

The old design returned `ExecuteResult { .response, .writes }` with
a tagged union (`Write { .put_product, .update_product, ... }`). This
looked inspectable but nobody inspected it — no test asserts on the
writes array. The fuzzer and auditor check outcomes: "I created a
product, can I get it back?" They query the database after commit.

`db.execute` with SQL replaces the tagged union with the actual
mutation. Assert outcomes, not mechanics. The writes array was
mechanics. The database state after commit is the outcome.

## Write queue, not direct execution

Handle calls `db.execute` but it doesn't execute SQL immediately. It
records SQL + params into a write queue. The framework drains the queue
after handle returns, inside the transaction.

Why:
- **Handle stays deterministic.** Same context → same queue + same
  status. No IO during handle.
- **Framework owns transactions.** All writes in a tick share one
  begin_batch/commit_batch.
- **Uniform API.** Zig-native and sidecar handlers write the same code.

## No await, no async, no callbacks

The tick model eliminates async/await:
- Storage busy → prefetch returns null, retry next tick
- External calls (Stripe, Auth0) → handle dispatches a worker with
  `worker.<name>(id, body)`; the worker's result arrives later as its
  own operation, through the same pipeline

The single-threaded event loop does the scheduling. Handle never waits
on anything. See `decision-worker-api.md`. (An earlier version of this
section described workers polling over HTTP; that prototype was
deleted.)

## Handle is not pure

Handle has a side channel — the write queue. You can't test it by
just checking the return value. In practice, this doesn't matter.
The real tests are end-to-end (sim tests query DB after commit).
The queue is deterministic (same input → same queue). It's
structurally the same as returning a writes array, with better
ergonomics.

## Handle returns just the status

No writes array. No response wrapper. The one exception is the
session: a handle that signs the browser in or out returns
`{ status, session: { signIn: "<user id>" } }` or
`{ status, session: "signOut" }`, and the framework sets the cookie
after the commit. There is no session table to write
(`docs/internal/decision-sessions.md`).
