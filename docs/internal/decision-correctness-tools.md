# Correctness tools are built for the framework, then given to its users

The owner, 2026-12-25: "a moto for us is we build correctness tools for
the framework and then expose them to the user".

**A tool that finds bugs in the framework is not finished until an
application can use it, or it is written here why it cannot.** The
framework's own bugs prove the tool; then a developer gets it without
building it.

What makes this possible is already kept: a handler is given its time,
its randomness and its rows, so the same input gives the same answer
(`decision-handler-determinism.md`), and the build knows every
operation, status and table.

| The framework's tool | For an application |
|---|---|
| Refusals at compile time | the build's errors (`docs/guide/build-errors.md`) |
| A recorded failure, run again | `failures` and `replay` (`docs/guide/failures.md`) |
| The same input gives the same bytes | `replay --all`, for the calls that were recorded |
| Random sequences found by a seed (`src/*_fuzz.zig`) | **none: the next gap** |
| Simulation: faults, crashes, time (`src/sim*.zig`) | **none: the next gap** |
| A simple model checked against the real thing | **none: the next gap** |
| Every check in one command (`src/scripts/gates.sh`) | none |
| Benchmarks and guards against a slowdown | none |
| Bugs planted to prove a test notices | none |
| Our style rules (`src/tidy.zig`) | not given: style belongs to the language's tools (`decision-build-rules.md`) |

What a developer writes is their business rules, as checks on their
data; the framework does the rest. The work on the gap is
`docs/plans/developer-primitives.md`, phase 4.
