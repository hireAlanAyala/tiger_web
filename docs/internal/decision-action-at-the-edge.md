# Decision: "action" at the edge, "operation" inside

Owner, 2026-12-24: "I like action"; "Lets do edge and itll keep use
flexible to see if this name sticks".

## The rule

A user of the framework sees **action**: the browser's global
(`action.<name>(id, data)`), the SDK's export a worker names its result
with (`import { action } from "tigerweb-node"`), the context's field
(`ctx.action`), build errors, CLI output, the failure page, log lines a
developer reads under `dev`, the guide, the scaffold and the example.

The framework's source, the wire protocol, the write-ahead log, the
manifest, the registry (`operations.json`), the generated project file,
the vectors and the failure record say **operation**, TigerBeetle's
word. The two are the same thing.

`SessionAction` became `SessionChange` (`session_change`) in the same
change, so that "action" means one thing. Its wire values did not
change.

The name is on trial. So every format was left alone on purpose: if
the name does not stick, only words change back, and no file, frame or
log entry written meanwhile needs reading twice.

## Where the boundary runs

Kept as "operation", because a tool or the user's own code parses it:

- `--export=<file>.json` (a CALL as text): the key `"operation"`. The
  messages about it keep the field's name as their prefix
  (`operation: "x": no action of this build has that name`).
- A worker's failure data, given to the failure action as `ctx.data`:
  `ended: "operation_failed"` and `named.operation`. The server builds
  it, it is the body of a log entry, and handlers compare against it.
- The decoded fields `failures` prints for a recorded answer
  (`operation 7`): the wire frame's field names.
- `operations.json`, `operations.ts`, `live_operations`, the manifest's
  `operation` and `operations` keys, and the generated files' comments.
- "the operations file" in the scanner's errors about `operations.json`
  and "operation registry" in the pairing refusal: both name that file.
- Diagnostics that check the generated project file
  (`framework/project.zig`): they speak of its fields.
- The SDK's internal names (`OperationKind`, `OperationValues`,
  `OperationCall`, parameters and locals), which are not exported.
- A migration already applied (`examples/ecommerce-ts/migrations/`):
  its comments are history.
- `docs/internal/`, `docs/plans/` and `HANDOFF.md`: history.
- `docs/guide/sidecar-protocol.md`, for adapter authors: the wire's
  words, with one note at its top that an operation is an action.

Changed, though read back by tests: the failure page's and `failures`'
`action` label (padded to the old column), the dev log lines, and the
build errors' kinds (`client_action_unknown`, `action_name_too_long`).

The old name is refused with the new one: `client_operation_renamed`
for a page that calls `operation.<name>(...)` on an action of its
project, `operation_renamed` for `operation` imported from the SDK.
