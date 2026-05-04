# Tiger Web — Active Work Tracker

A working tracker for the multi-language sidecar effort and the bugs surfaced
during the 2026-05-04 audit. Cross-references the formal docs but lives at
the repo root for visibility.

**See also:**
- `docs/internal/decision-multi-language-sidecar.md` — the architectural spec
- `docs/plans/multi-language-adapters.md` — the formal phased plan
- `docs/plans/todo.md` — older, broader backlog

---

## Bugs found 2026-05-04

Status: ✅ fixed | 🔧 in progress | 🔴 open | 🟡 deferred

### Fixed this session

- ✅ **CRC pre-image mismatch — TS↔Zig sidecar handshake failed for 14 days**
  (since commit c06ccf1, 2026-04-22). TS used LE pre-image per
  `shm_layout.crcFrame`; Zig `message_bus.zig` used BE wire bytes.
  Fixed in **commit 52acc13** by aligning Zig to the LE convention.
  *Note:* Phase 1 of the multi-language plan flips both sides to BE-
  everywhere, which is the spec-correct convention. 52acc13 unblocked
  the pipeline for the audit; Phase 1 lands the long-term shape.

- ✅ **`shm.node` failed to dlopen on Arch Linux** — Zig's `linkLibC()`
  emitted `NEEDED: libc.so` but on Arch (and modern glibc distros)
  `/usr/lib/libc.so` is an ASCII linker script. Fixed in **commit
  f33a8ed** by adding `patchelf --replace-needed libc.so libc.so.6`
  as a post-build step in `build.zig` for x86_64-linux and aarch64-linux.

- ✅ **`focus dev` failed with ERR_MODULE_NOT_FOUND for `shm_layout.ts`** —
  the file existed in source but was missing from `focus.zig`'s
  `package_files` embed list. Fixed in **commit 2679904** by adding
  the embed entry.

- ✅ **Stale path in `examples/ecommerce-ts/test.ts`** — imported
  `../../generated/testing.ts` (pre-`src/` migration path). Fixed
  in **commit 28d4979**, then test.ts replaced wholesale by the
  TB-shape integration smoke (commit **961c965**) and 9 sim tests
  (commit **b492cb2**).

- ✅ **5th stale path: `charge_payment.ts:4`** — imported
  `../../../generated/types.generated.ts` instead of `../../../src/generated/...`.
  Fixed in **commit c1fc231** along with the new tidy `.ts` import-walk
  check that catches this class going forward.

### Open

- 🔴 **`GET /products` returns `charge_payment` handler's output**
  (`<div>Payment confirmed for order ...</div>`). Discovered while
  testing post-CRC-fix sidecar throughput. The dispatch table is
  routing `list_products` to the wrong handler under at least some
  conditions. Not yet root-caused. **P0 for sidecar pipeline correctness.**

  *Reproduction:* start sidecar mode (`focus dev` or manual tiger-web +
  sidecar), seed a product via `POST /products`, then `curl
  http://localhost:3001/products`. Returns charge_payment HTML body.

  *Hypothesis to test:* operation enum value or dispatch index lookup
  is off by one or aliased. Compare `src/generated/operations.generated.zig`
  against `examples/ecommerce-ts/focus/operations.generated.zig` —
  enum ordinals may have drifted between the two manifests.

- 🔴 **`create_order.ts` 2-RT capture broken — `Cannot read properties
  of undefined (reading 'length')` on `items.length` under load.**
  Root cause: TS sidecar's prefetch capture mechanism uses regex
  on `mod.prefetch.toString()` to extract return-key names. The
  regex matches `return { ... }` (object literal) but NOT `return queries;`
  (variable form). create_order's prefetch returns a variable
  populated in a loop with template-string keys (`product_${i}`),
  triggering the regex miss. Result: `capturedKeys` empty, `prefetched`
  empty, handler reads `undefined.length`.

  *Compounding:* the prefetch is `async` and uses `await` — even if
  the regex matched, the synchronous capture path wouldn't observe
  the `db.query` calls that happen inside the awaited Promise.

  *Fix:* Phase 3 of the multi-language plan (drop source-text regex,
  enforce sync prefetch with literal-object return). Until Phase 3
  lands, the handler can be rewritten to a single `IN (?, ?, ...)`
  query with sync prefetch — but this is a band-aid; the framework
  needs the structural fix.

  *Status:* attempted rewrite in this session; reverted because of
  unrelated row-id encoding leak (raw `Uint8Array` LE bytes for UUIDs)
  and the dispatch routing bug above.

### Deferred

- 🟡 **Annotation scanner warnings on 4 native Zig handlers** — `scan
  -- src/handlers/` reports *"execute() call but no SQL string literal —
  cannot validate"* for `delete_product`, `add_collection_member`,
  `remove_collection_member`, `update_product`. These call `db.execute`
  via a helper rather than inline literal SQL, so the scanner can't
  see the SQL to validate. Pre-existing; not from this session.
  Either rewrite the handlers to use literal SQL (lose the helper)
  or formally exempt them in the scanner with a comment marker.
  No urgency; SQL itself is correct.

- 🟡 **Codegen drift in `examples/ecommerce-ts/focus/*.generated.zig`** —
  `npm run build` produces unformatted output that fails `zig fmt --check`.
  Manual `zig fmt` on the files brings them back to HEAD. Tracked as
  the "Codegen output should emit `zig fmt`-clean" entry in
  `docs/plans/todo.md`. Two clean fixes:
  1. Have `cmd_build` in `focus.zig` run `zig fmt` post-emit.
  2. Have `emit_routes_zig` / `emit_operations_zig` build a
     `std.zig.Ast` and call `tree.render` to produce fmt-clean
     output in-process (TB-style "right primitive").

---

## Plan: Multi-Language Adapter Implementation

Detailed phases live in `docs/plans/multi-language-adapters.md`. This
section is the working checklist with current status.

### Phase 0 — Spec
- ✅ Decision doc landed (`docs/internal/decision-multi-language-sidecar.md`,
  commit 1b6cf3a).
- ✅ Plan doc landed (`docs/plans/multi-language-adapters.md`, commit 1b6cf3a).

### Phase 1 — Wire-format unification (BE everywhere + UUID type tag)
- 🔴 Flip CRC pre-image to BE in `shm_layout.{zig,ts}`.
- 🔴 Flip CRC pre-image to BE in `message_bus.zig` (undo parts of 52acc13).
- 🔴 Update `sim_sidecar.zig`, `message_bus_fuzz.zig`, message_bus
  unit tests, and the `frames.bin` test vector.
- 🔴 Add a live-socket Zig↔TS test that exercises every wire frame
  type — the missing test category that let c06ccf1 ship.
- 🔴 Add `TypeTag.uuid = 0x07` to row-format protocol; update scanner
  to emit it for `BLOB(16)` columns marked UUID; update `serde.{ts,zig}`
  to decode to language-native types (hex string in TS, `u128` in Zig).

### Phase 2 — SQL parameter array binding
- 🔴 Add `TypeTag.array` to the param wire format.
- 🔴 Implement array expansion in the SQL emitter (`src/storage.zig`).
- 🔴 Update TS adapter's `db.query_all` to detect array params.
- 🔴 Add native Zig `storage.query_all` array-param overload.
- 🔴 Rewrite `examples/ecommerce-ts/handlers/create_order.ts` to use the
  array form. Closes the create_order bug listed above.

### Phase 3 — Prefetch capture refactor (drop source-text regex)
- 🔴 Drop `mod.prefetch.toString()` regex from `packages/ts/src/sidecar.ts`.
- 🔴 Define the contract: prefetch is sync, returns object whose keys
  match what the handler will read.
- 🔴 Update annotation scanner to reject `async` prefetch in TS at
  build time with a clear error pointing to the spec.
- 🔴 Update all TS handlers in `examples/ecommerce-ts/handlers/` to
  drop `async` and return literal objects.

### Phase 4 — Documentation
- 🔴 `docs/guide/handlers.md` — same handler in Zig and TS side-by-side.
- 🔴 `docs/guide/wire-protocol.md` — extracted from spec §1, suitable
  for someone implementing a new adapter from scratch.
- 🔴 `docs/guide/adapter-implementer.md` — Layer 2 + adapter contract.

### Phase 5 — Rust adapter (strict-typing stress test)
- 🔴 Create `packages/rust/` Cargo workspace.
- 🔴 Implement wire encode/decode against the spec.
- 🔴 Implement the synchronous capture proxy.
- 🔴 Port `get_product` (simplest) then `create_order` (hardest).
- 🔴 Stand up Rust↔Zig integration test (TB-shape, like
  `src/integration_tests.zig`).
- 🔴 **Spec revision pass** — where Rust pinches, accept (note in spec
  § "Tensions accepted") or fix (revise spec, propagate to TS).

### Phase 6 — Other languages (deferred until Rust stable)
- 🟡 Go adapter
- 🟡 Ruby adapter
- 🟡 PHP adapter

---

## Sequencing recommendation

Suggested order, with reasoning:

1. **Fix the dispatch routing bug** (`GET /products` → charge_payment).
   P0 because it makes any sidecar benchmark / measurement meaningless.
   Not part of any planned phase; standalone investigation.

2. **Phase 1** (wire-format BE unification + UUID type tag).
   Smallest, mechanical, removes existing convention drift, doesn't
   touch handler code. Closes the LE-vs-BE confusion permanently.

3. **Phase 2** (array binding) and **Phase 3** (prefetch refactor)
   together — they're coupled. Phase 2 enables the create_order rewrite;
   Phase 3 makes the rewrite spec-correct (sync, no regex). Closes
   the create_order bug and prevents future async-prefetch regressions.

4. **Phase 4** (docs) — once the TS adapter is spec-correct, capture
   it in the guide. The Zig+TS side-by-side is the proof the API is
   uniform.

5. **Phase 5** (Rust) — spec validation under strict typing. Expect
   spec revisions; that's the point of doing Rust before Go/Ruby/PHP.

6. **Phase 6** (other languages) — optional, demand-driven, deferred
   until Phase 5 has been live long enough to establish the spec's
   stability.

Items 2-4 are the minimum viable end state for "sidecar pipeline works
and is documented." Items 5-6 are multi-language enablement.

---

## Update log

- **2026-05-04** — initial creation. Bugs from session 2026-05-04 audit
  catalogued; multi-language plan tracked. CRC, libc.so, embed-list,
  and stale-path fixes already shipped (52acc13, f33a8ed, 2679904,
  28d4979, c1fc231, 961c965, b492cb2). Two open bugs (dispatch routing,
  create_order capture) blocking sidecar correctness; 6 plan phases
  ahead.
