# Plan: Multi-Language Adapter Implementation

**Status:** active.
**Goal:** implement the spec in `docs/internal/decision-multi-language-sidecar.md` across the existing TS adapter and prepare for Rust as the next.
**Sequencing principle:** wire-format unification first (smallest, language-agnostic), then TS adapter cleanup, then a second-language adapter to prove the spec under real strict-typing pressure. Don't add languages 3-6 until Rust has shipped — first contact will surface spec gaps that need to be fixed once.

---

## Phase 1 — Wire-format unification (BE everywhere + UUID type tag)

**Touches:** `src/framework/shm_layout.zig`, `packages/ts/src/shm_layout.ts`, `src/framework/message_bus.zig`, `src/sim_sidecar.zig`, `src/message_bus_fuzz.zig`, message_bus unit tests, `packages/ts/test/protocol_test.ts`'s committed `frames.bin`.

**Steps:**

1. Flip CRC pre-image to BE in `shm_layout.{zig,ts}`. Update both call sites and round-trip tests.
2. Flip CRC pre-image to BE in `message_bus.zig` (undo parts of commit 52acc13's LE convention). Update sim and unit tests that hard-coded the LE pre-image.
3. Regenerate `packages/ts/test/protocol_test.ts`'s `frames.bin` test vector. Verify cross-language CRC round-trip.
4. Add a live-socket Zig↔TS test that exercises every wire frame type. The absence of this test was the c06ccf1 regression's root cause and must not return.
5. Add `TypeTag.uuid = 0x07` to the row-format protocol. Update annotation scanner to emit `uuid` tag for `BLOB(16)` columns marked as UUID in schema. TS `serde.ts` decodes to lowercase hex string. Zig `serde` decodes to `u128`.

**Done when:** `zig build ci -- smoke` is green, the live-socket test passes, and a sidecar-mode HTTP request returns the expected response with the new wire format.

---

## Phase 2 — SQL parameter array binding

**Touches:** `src/storage.zig`, `packages/ts/src/sidecar.ts`, the protocol's `param` wire format, every handler that does an `IN (...)` query.

**Steps:**

1. Add `TypeTag.array` to the param wire format. Length-prefixed sequence of typed values.
2. Implement array expansion in the SQL emitter (Zig storage layer): a `?` placeholder followed by an array param expands to `?,?,?...` of the right cardinality at bind time.
3. Update TS adapter's `db.query_all` to detect array params and serialize as `array` type.
4. Add native Zig `storage.query_all` overload that accepts a slice and serializes as an array param (existing handlers using N-queries-in-a-loop can stay; new code uses the array form).
5. Update `examples/ecommerce-ts/handlers/create_order.ts` to use the array form. This was the canonical broken handler; it becomes the canonical fixed handler.

**Done when:** create_order handler works end-to-end via the sidecar pipeline; sim tests covering IN-clause queries pass.

---

## Phase 3 — Prefetch capture refactor (drop source-text regex)

**Touches:** `packages/ts/src/sidecar.ts`, `src/annotation_scanner.zig`, every TS handler currently using async prefetch.

**Steps:**

1. Drop `mod.prefetch.toString()` regex from sidecar.ts.
2. Define the contract: prefetch is sync, returns object whose keys identify the row sets the handler will read. `db.query_all` returns a typed sentinel that gets resolved by the framework.
3. Update annotation scanner: detect TS prefetch functions that use `async` / `await` and reject at build time with a clear error pointing to this spec.
4. Update all TS handlers in `examples/ecommerce-ts/handlers/` to drop `async` from prefetch and return literal objects.

**Done when:** all TS handlers pass the new build-time check; sidecar pipeline works end-to-end; a regression test exists that asserts an async-prefetch handler fails to scan.

---

## Phase 4 — Documentation extraction

**Touches:** `docs/guide/`.

**Steps:**

1. Write `docs/guide/handlers.md` showing the same handler in Zig and TS side-by-side. This is the docs test from the spec — they should read as the same framework.
2. Write `docs/guide/wire-protocol.md` extracted from spec §1, suitable for someone implementing a new adapter from scratch.
3. Write `docs/guide/adapter-implementer.md` covering the Layer 2 (lifecycle) and adapter contract from the spec, with the contract checklist as a final summary.

**Done when:** a new contributor can read the guide pages and understand both how to write a handler and how to implement a new-language adapter without consulting source code.

---

## Phase 5 — Rust adapter (proof of spec under strict typing)

**Premise:** Rust's type system surfaces the most tensions earliest. If the spec survives Rust, it survives Go/Ruby/PHP/JS-with-types. Build Rust before any other new adapter.

**Steps:**

1. Create `packages/rust/` Cargo workspace with `tiger-core` (wire format, lifecycle), `tiger-sdk` (handler API surface), and `tiger-example-ecommerce` (one ported handler — start with `get_product`, simplest read path).
2. Implement wire-format encode/decode against the spec. Validate against committed test vectors from `packages/ts/test/`.
3. Implement the synchronous capture proxy for prefetch (returns typed sentinel; framework pairs sentinels with captured queries by struct field iteration).
4. Port `create_order.ts` to Rust. This is the spec's hardest test — IN-clause SQL, multi-step prefetch, write batch.
5. Stand up an end-to-end Rust↔Zig integration test analogous to `examples/ecommerce-ts/test.ts` (but TB-shape, not subprocess scenarios — see `src/integration_tests.zig`).
6. **Spec revision pass.** Where Rust pinches, document the pinch and decide: accept (note in spec § "Tensions accepted") or fix (revise spec, propagate to TS adapter). **Rust is the spec's first real implementation challenge; expect revisions.**

**Done when:** a Rust handler running through the SHM sidecar pipeline serves a request end-to-end with parity to the TS handler. Spec is updated with any new tensions discovered.

---

## Phase 6 — Other languages (deferred)

Go, Ruby, PHP follow the Rust template. Each adapter is roughly:

- Implement wire encode/decode for the host language
- Implement the synchronous capture proxy
- Provide the four lifecycle entry points
- Port one example handler
- Stand up an end-to-end test

If a given language's adapter discovers a spec gap, **fix the spec and propagate to all earlier adapters before merging the new one.** This is the discipline that prevents per-language drift.

**No language gets to define its own conventions.** If Go developers think they need struct tags for prefetch declarations, they can build a layer on top of the base SDK in their own crate. The base API stays uniform.

---

## Risks and mitigations

| Risk | Mitigation |
|---|---|
| Phase 1 churns committed test vectors | One-time cost; small files, mechanical regen |
| Phase 3 breaks existing TS handlers | Build-time error (not runtime); migration is mechanical (drop `async`) |
| Rust spec revision invalidates earlier work | Acceptable — spec is "active" until Rust ships, not "frozen." Revisions propagate to TS first |
| Six languages turn into six maintenance burdens | Hold the line: don't ship languages 3-6 until language 2 (Rust) has been live for a meaningful period and spec has stabilized |
| Per-language community pressure to add native idioms (macros, ORM, etc.) | Layered convenience — spec base is plain functions; convenience layers can be added per-language without changing the wire or lifecycle |

---

## Done criteria for the whole plan

When all phases complete:

1. Wire format is BE everywhere, has dedicated UUID type tag, supports array param binding.
2. TS adapter passes all current tests and the sidecar pipeline serves requests end-to-end.
3. Rust adapter exists and passes parity tests with TS.
4. Documentation shows the same handler in Zig, TS, and Rust side-by-side as proof the API is uniform.
5. The spec has survived first contact and any revisions are reflected back into all adapters.
6. This plan file gets deleted (per `docs/plans/` lifecycle).
