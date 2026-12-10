# Decision: two shops, each with its own schema

**Date:** 2026-12-10. **Decided by:** the owner.

## What each shop is for

- `examples/ecommerce-zig/` (the Zig shop) is the native reference.
  The simulation (`zig build test`), the shop's fuzzers (`tiger-fuzz`),
  the benchmarks and the integration test (`test-integration`, which
  spawns the shop's server) run on it. It holds only what those tests
  and benchmarks use.
- `examples/ecommerce-ts/` (the TypeScript shop) is the example: the
  shop as a user of the framework writes it. It grows with each
  feature, since every lifecycle lands in the TypeScript SDK (the
  owner's MVP, 2026-12-07: Zig parity is not required). It is the
  end-to-end test of the SDK (`test-project` runs it with the real
  sidecar), and the sidecar simulation (`test-sidecar`, and the
  `sidecar_answer` fuzzer in `tiger-fuzz-sidecar`) is compiled from its
  generated project file.

## The decision

The two shops are not kept in sync. Each owns its schema, its handlers,
its routes and its HTML. A feature added to the example is not written
again in Zig, and nothing checks that the two are alike. What must be
the same between native and sidecar is the framework's behaviour, and
that is proved by framework tests, not by two copies of an application.

## Why

eba8a9e (2026-12-05) added a check to CI's example script that the
TypeScript shop's `schema.sql` was byte-identical to the Zig shop's
("The example is the shop over again in TypeScript, on the same
tables"). Eight hours later bf4f105 added six worker columns to the
TypeScript schema only. Nothing ran the check until CI ran on
2026-12-10 (no commit had been pushed since May, and the local gates
did not run it); da9cbed then made the bytes equal by adding the six
columns to the Zig shop, which does not use them (schema version 3 to
4, displacing the v2-to-v3 migration), and moved the comparison into
`ci -- smoke`. The comparison held two texts equal and said nothing
about behaviour: nothing compares what the two shops do, and they
already differ in routes, statuses, stored values and pages (listed
under "A differential test of the two runtimes" in
`docs/plans/todo.md`). The comparison and the six columns were taken
out again the same day; the Zig shop's schema is version 3 as before
da9cbed.

## What stays shared, and where it is tested

The framework's behaviour on either runtime: routing, prefetch, the
mutation turn, the commit and its log entry, limits, the failure page,
workers.

- **Native handlers:** `src/sim.zig` (`zig build test`: the shop's
  server under `SimIO`, PRNG-driven HTTP requests with faults),
  `src/state_machine_test.zig` (in `unit-test`), the shop's own tests
  (`shop-test`), the `tiger-fuzz` fuzzers that run the shop
  (`state_machine`, `codec`, `render`), `src/integration_tests.zig`,
  and the benchmarks (`state_machine_benchmark.zig`,
  `benchmark_load.zig`).
- **Sidecar answers:** `src/sim_sidecar_*.zig` (`test-sidecar`: a
  sidecar simulated in Zig against the TypeScript shop's generated
  project), `src/sidecar_answer_fuzz.zig` (any bytes as an answer:
  refused whole or applied exactly), `packages/ts/test/*`
  (`test-adapter`), and `src/project_tests.zig` (`test-project`: the
  CLI, a built server and the real sidecar, including the example
  shop's three workers).
- **Native held to the sidecar's rules:** `src/sim_sidecar_native.zig`
  gives one operation of the sidecar simulation's project a Zig handle
  and checks that its worker dispatches, writes and pages are held to
  the same limits and outcomes as a sidecar's. It is the one place the
  two runtimes meet in one binary.

## What was given up

- The schema comparison, which caught one real divergence, though only
  as a difference of text.
- The intention, never enforced, that the two shops behave alike. It
  could have been a differential test (one request sequence through
  both, rows and pages compared, the second implementation as the
  judge). That test does not exist; it is an open item, not scheduled,
  in `docs/plans/todo.md` ("A differential test of the two runtimes on
  a common core of the shop").
- The Zig shop no longer shows features the TypeScript SDK gains
  (workers already), so a framework path reached only by those features
  is tested through the sidecar alone, plus `sim_sidecar_native.zig`
  where it applies.
