//! Single source of truth for the real fuzzer set.
//!
//! Imported by:
//!   - `fuzz_tests.zig` — comptime-validates that its `Fuzzers` struct
//!     covers every name here (plus the synthetic `canary` + `smoke`).
//!   - `scripts/cfo.zig`  — builds the `Fuzzer` enum + weights table.
//!   - `scripts/devhub.zig` — drives the kcov coverage pass.
//!
//! Adding a new fuzzer:
//!   1. Add the name here.
//!   2. Add `.{name} = @import("...")` to `fuzz_tests.zig:Fuzzers`.
//!   3. Add a weight to `scripts/cfo.zig:Fuzzer.weights`.
//!   4. devhub kcov coverage picks it up automatically.

pub const names = [_][]const u8{
    "state_machine",
    "replay",
    "wal_recovery",
    "message_bus",
    "row_format",
    "worker_dispatch",
    "codec",
    "render",
};
