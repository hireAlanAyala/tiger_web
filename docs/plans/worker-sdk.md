# Workers that work end to end

`todo.md` marked the worker system DONE. The server-side pieces exist
and are fuzzed in isolation, but no worker can run end to end. This plan
closes the gap. Design: `docs/internal/decision-worker-api.md`.

## Defects found 2026-12-04

Found by reading the dispatch path from the SDK to the WAL. A is
confirmed by a failing test; the rest by code reading and each needs a
test before its fix.

| | Defect | Where |
|---|---|---|
| A | ✅ fixed. A completion took a pipeline slot without a sidecar channel. Verify builds crashed in `invariants()`. By reading, other builds left the slot in `.render` with nothing to reset it, so a few completions would use up every slot. Regression from substep 2.4-C. | `process_worker_completions` |
| B | ✅ fixed (step 5). The failure flag is computed and only logged. The sidecar never learns the worker failed, and a failed worker's error text is sent as the body, which the SDK then parses as JSON. | `process_worker_completions`, `sidecar.ts` `dispatchHandleRender` |
| C | ✅ fixed (step 6). A worker that hits its deadline never runs its completion handler. | `check_worker_deadlines` |
| D | ✅ fixed (step 4). Only the first dispatch from a handle survives. The pending index keys on WAL op and all dispatches from one handle share an op. | `PendingIndex.add`, `add_slot_dispatches_to_pending` |
| E | ✅ fixed (step 2). After a restart, a recovered dispatch completes into the wrong handler: recovery records the dispatching operation, the live path records the worker's. | `wal.zig` `recover_dispatches` |
| F | ✅ fixed (step 5). `ctx.id` is all zeros in every completion handler. The `// id field` directive reaches the manifest and nothing reads it. | `process_worker_completions` |
| G | ✅ fixed (step 5; the types and the scanner check are step 7). Handlers cannot dispatch: `worker` is never passed to `handle`. `ctx.worker_failed` is never set. | `sidecar.ts` |
| H | ✅ fixed (step 5). The dispatch body is dropped. The encoder has no case for an object and writes null, so the worker sees `body = {}`. | `sidecar.ts` dispatch section |
| I | ✅ fixed (step 3). If the sidecar dies while a completion is in flight, the worker's result is lost, the dispatch stays `in_flight` until restart, and the worker runs again after restart. | `process_worker_completions`, `cancel_slot_with_503` |
| J | ✅ fixed (step 4). Dispatches made by a completion handler go into the in-memory index but not the WAL, so they vanish on restart. | `slot_append_wal` |
| K | The example cannot run: worker handlers write `payment_status`, `image_status`, `email_status`, which are in no schema, and no handler calls a worker. | `examples/ecommerce-ts` |
| L | (Fixed in step 7: a worker the server gave up on no longer writes into a slot that has moved on to another worker. A window remains between its check and its write; closing it needs the server to wait for the sidecar before it reuses a slot.) Fixed 2026-12-05: a restarted sidecar ran the last worker of every slot again, and abandoned one that was running. A slot now names the process its CALL is for, and the server decides what happens to a worker whose process ended (`decision-worker-architecture.md`, "The server owns which worker runs where"; `protocol_version` 7). | `worker_dispatch.zig`, `sidecar.ts` worker client |

## Steps

Each step is one commit, gates green, test first. Order is by
dependency: the harness, then server correctness, then the wire, then
the SDK that speaks it.

- [x] **1. Lifecycle sim test + fix A.** `sim_sidecar.zig` plays the
  sidecar and the worker: dispatch, worker RESULT, completion, WAL
  entry, slot released. Three tests (success, failure, more lifecycles
  than slots).
- [x] **2. One function for "which operation completes this dispatch"**
  (E). `pending_dispatch.completion_operation`: the worker's own
  operation. `PendingDispatch.init` is the only place an entry is made;
  the live path and recovery both call it. Test: dispatch, restart from
  the WAL, complete, assert the completion operation
  (`sim_sidecar.zig`; the harness can now restart its server).
  - A dispatch that names no worker is refused with the whole RESULT
    (503, nothing applied or logged), as is one that is cut short or
    over a limit; the section used to be cut silently at the first bad
    entry. Recovery skips such a dispatch with a warning: the log is
    read from disk and may be another project's.
  - A completion or dead-dispatch entry in the log carries the worker's
    operation. The tests wrote `complete_order` there, an operation of
    the shop, and the integration test built its pending entries by
    hand with the dispatching operation: the defect, copied.
  - The log tests, the worker integration tests and the replay fuzzer
    have operation lists of their own. They used the shop's, in which
    nothing is a worker. The replay fuzzer now also logs dispatches
    that name no worker and asserts recovery skips them.
  - Found on the way: the sidecar simulation's clock was a pointer into
    a returned function's stack (fixed in its own commit).
- [x] **3. Hold the worker result until the completion commits** (I).
  A worker entry has a fourth state, `delivering`: the result is with a
  completion handler that has not committed. The entry is released in
  `commit_execute_writes`, with the pending index, and not on send.
  - A completion slot that ends any other way (`pipeline_reset`: its
    sidecar died, its RESULT was refused or never came, the CALL could
    not be sent) puts the entry back to `completed`, and the result is
    delivered again.
  - Redelivery is bounded: `worker_completion_deliveries_max` (3). After
    that the dispatch is dead.
  - A completion whose write fails is dead at once: the same result
    would fail the same way.
  - Dead means a `dead_dispatch` entry in the log, so a restart does
    not run the worker again. One function for it
    (`worker_resolve_dead`), shared with the deadline.
  - Tests (`sim_sidecar.zig`): the sidecar is killed between the
    completion CALL and its RESULT; a completion returns a write that
    breaks a constraint; a completion is answered with a RESULT the
    server refuses every time. Each fails on the server before this
    step.
  - Still true, by design: the result is held in memory. If the server
    itself dies before the completion commits, the dispatch is pending
    in the log and the worker runs again. A worker is at-least-once.
- [x] **4. Dispatch identity (op, index)** (D, J). A dispatch is known
  by the log entry that recorded it and its place in that entry
  (`pending_dispatch.DispatchId`). The log header grew from 64 to 80
  bytes (`completes_index`, reserved bytes that must be zero).
  Completion entries carry their own dispatches. Tests: two dispatches
  from one handle both complete; a completion that dispatches survives
  a restart; the replay fuzzer's model is by identity, with one to four
  dispatches an entry.
  - **A log written before this step is not read.** Its first entry
    has the old 64-byte header, so the server refuses the file as not
    its log (it does not delete it). There is no migration: nothing
    has been deployed.
  - Found on the way and fixed: with the table of pending dispatches
    full (`in_flight_workers_max`, 16), a handler's dispatches were
    logged and then dropped from memory, to come back at the next
    start. The handle RESULT is now refused (503) before anything is
    logged. And a completion that dispatches now frees its own place
    first, as recovery does.
- [x] **5. Fixed dispatch args + `worker_completion` CALL** (B, F, G,
  H). Dispatch args are `[id: 16][body JSON]`; a completion is its own
  CALL with an outcome byte; `ctx.id` is the id that was dispatched,
  after a restart too; the `// id field` directive is gone;
  `protocol_version` 6. `sim_sidecar.zig` tests the server side, and
  `test-project` runs the exchange against the real TypeScript sidecar:
  a handler dispatches, the worker reads the item and returns, its
  handler writes what it was given (and the same for a worker that
  throws).
  - `worker` was made the third argument of `handle` here, without
    the owner. Reverted on the owner's decision: it is an SDK
    primitive, `import { worker } from "tigerweb-node"`
    (`decision-worker-api.md` §2).
  - A worker's return value past `worker_result_max` is a failure. It
    was cut to the limit and passed on as a success.
  - The worker limits are protocol constants now (`protocol.zig`,
    generated into `protocol_generated.ts`), so the sidecar refuses a
    fifth dispatch or an oversize body where the handler made the call.
- [x] **6. Dead dispatches complete** (C). Past its deadline a worker
  ends as an answered one does, with `outcome = dead` and no result:
  the same delivery, the same commit, one log entry for the handler's
  writes and the dispatch's end. A late RESULT finds nobody waiting.
  `append_dead_dispatch` is left for a dispatch whose own completion
  handler will not commit.
  - A worker CALL that is too large cannot exist: the largest name and
    args fit a slot, asserted at compile time, and `dispatch` no
    longer returns "could not send".
  - Not tested against the real sidecar: the deadline is 30 seconds
    and a constant. The sidecar's code for `dead` is the code for
    `failure` (`outcome !== 0`), which `test-project` runs.
- [x] **7. SDK.** `Workers`, `WorkerContext`, `ReadDb` and
  `CompletionContext` (`worker_failed: boolean`) are exported from
  `tigerweb-node`. The scanner rejects `worker.<name>(` with no
  `[worker] .<name>`. A worker's `db.query` that fails rejects; it
  resolved as "no rows". `test-project` runs all of it against the
  real sidecar.
  - One parameter encoder (`writeTypedParam` in `serde.ts`) for a
    handler's writes, its prefetch and a worker's queries. The three
    hand-written copies cut a fraction to a whole number (`2.5` was
    written as `2`), and wrote a boolean, or anything else they did
    not know, as NULL. A value SQL has no type for now throws.
  - A worker's result over the limit is refused in the sidecar, with
    the worker's name, and is not written to the slot.
  - A worker the server gave up on no longer writes into its old slot
    (the second half of L).
  - Found on the way and fixed in its own commit: the server's cache
    of statements prepared from sidecar SQL could answer one query
    with another's statement (`storage.zig`).
- [x] **8. Example** (K). Schema columns; `create_order` dispatches
  `charge_payment`; `complete_order` dispatches `send_order_email`;
  `update_product` dispatches `process_image`. `zig build test-project`
  runs the example's handlers as a project against the real server and
  the real TS sidecar and drives an order to `paid`, its email to
  `sent` and a product to its thumbnail (`project_tests.zig`, "example
  shop").
- [ ] **9. Docs.** Done: the worker guide (`docs/guide/workers.md`);
  `decision-worker-architecture.md` corrected;
  `packages/vectors/version.json` deleted (it said protocol 2 and
  nothing read it). Left: delete this plan, once the open item below
  (a failed log write) is settled and L has gone to `todo.md`.

Landed alongside step 1 (2026-12-04, not plan steps):

- READY carries the operation-registry checksum; a sidecar built from
  a different registry than the server binary is refused at pairing
  (`sidecar: operation registry mismatch`, sim test in
  `sim_sidecar.zig`). Steps 5 and 8 build on `protocol_version` 2.
- The scanner's `worker_failed` check matches the identifier as a code
  token (not in a comment, a string, or a longer name). It still only
  proves the completion handler reads the flag, not that it branches
  on it.

Carried over from `project-compile.md` when it was closed:

- ✅ done (step 6): it cannot happen. A worker dispatch whose frame is
  too large stayed pending for ever and logged a warning on every poll
  (`dispatch_pending_workers`).
- ✅ done (step 5, first commit). The worker region's `request_id` was
  32 bits and wrapped; it is 64 like the request region's, and both
  use the frame builders in `protocol.zig` (`wire.zig`, the worker
  region's own copy, is deleted).

## Open before the plan is complete

- **A failed write to the log** (`wal.zig` `append_entry`). Decided by
  the owner, 2026-12-05: keep running and warn, and do not hold workers
  back. Done: every entry takes its place in the numbering whether or
  not it is written, so no dispatch is dropped; the server warns once
  and then at every metrics interval, with counts
  (`decision-wal-dispatch-crash.md`, "When the log cannot be written").
  - ✅ done (owner approved, 2026-12-05): a marker written only by
    worker transactions, a lineage shared by the database and its log,
    and a start that sets aside what did not commit. A dispatch whose
    COMMIT failed no longer runs, and committed worker work missing
    from the log is reported at every start
    (`decision-wal-dispatch-crash.md`, "Decision: a marker for worker
    transactions"). A marker in every mutation (20 to 27% of
    small-write throughput) was not adopted, and replay at startup is
    not approved. Still as it was: a plain mutation lost from the log
    leaves no trace.
  - ✅ done: a restarted sidecar ran the last worker of every slot
    again (L). Three runs after a process ended is the owner's initial
    default (2026-12-05).
- **Sixteen dispatches waiting at once** (`in_flight_workers_max`). The
  seventeenth is a 503 for the request that made it. Reasoned, not
  measured; revisit with step 8's example under load.
- ✅ decided (owner, 2026-12-05): `worker` is the SDK's primitive,
  imported; `handle` takes `(ctx, db)`. `decision-worker-api.md` §2.
- **Completion render over SSE.** The reason a completion has a render
  is to push the result to the client. Nothing delivers it today. Needs
  its own design (which client, which connection) before step 8 can
  show a user-visible result.
- **Dispatch from native Zig handlers.** Worker dispatch exists only in
  the sidecar RESULT frame. The native `handle` path has no way to
  record one, which breaks Zig/TS parity and the mixed-runtime story.

## Not in this plan

- Fire-and-forget workers: not planned (owner, 2026-04-09). Remove the
  item from `todo.md`.
- Crons (`cron.md`), which dispatch workers and so come after.
- Build-time rejection of external IO outside workers.
