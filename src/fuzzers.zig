//! Single source of truth for the real fuzzer set.
//!
//! Imported by:
//!   - `fuzz_tests.zig` — comptime-validates that its `Fuzzers` struct
//!     covers every name of its binary here (plus the synthetic
//!     `canary` + `smoke`).
//!   - `scripts/cfo.zig`  — builds the `Fuzzer` enum + weights table.
//!   - `scripts/devhub.zig` — drives the kcov coverage pass.
//!   - `build.zig` — `zig build fuzz -- <fuzzer>` runs the binary that
//!     holds it.
//!
//! Two lists, one per fuzz binary, because a binary has one project
//! compiled in (`build_fuzz` in `build.zig` says why there are two).
//!
//! Adding a new fuzzer:
//!   1. Add the name here, to the list of the binary it runs in.
//!   2. Add `.{name} = @import("...")` to that binary's `Fuzzers` in
//!      `fuzz_tests.zig`, and its smoke event count.
//!   3. Add a weight to `scripts/cfo.zig:Fuzzer.weights` (and, for the
//!      sidecar binary, its build and run arguments there).
//!   4. devhub kcov coverage picks it up automatically.

/// Run by `tiger-fuzz`, compiled with the shop.
pub const names = [_][]const u8{
    "state_machine",
    "replay",
    "wal_recovery",
    "message_bus",
    "row_format",
    "worker_dispatch",
    "codec",
    "render",
    "cron",
    "live",
    "failure_record",
    "call_text",
    "json_validate",
    "client_markup",
    "client_page",
    "json_check",
    "prefetch_params",
    "migrations",
};

/// Run by `tiger-fuzz-sidecar`, compiled with the sidecar simulation's
/// project: a server that sends its requests to a sidecar.
pub const names_sidecar = [_][]const u8{
    "sidecar_answer",
    "mutation_turn",
    "streams",
    "worker_lifecycle",
    "files",
    "supervisor",
};
