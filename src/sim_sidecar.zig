//! Sidecar simulation tests — full-stack tests with deterministic IO.
//!
//! Exercises the complete 1-CALL sidecar pipeline through the real
//! Server + SM + MessageBus + Connection stack. SimSidecar acts as
//! the sidecar process: parses CALL "request" frames, builds combined
//! RESULT frames (operation + status + writes + html), injects via SimIO.
//! Hardcoded responses — tests the framework pipeline, not handler logic.
//!
//! This binary's project is the TypeScript example's, as `tiger-web build`
//! wrote it (`examples/ecommerce-ts/tigerweb/project.generated.zig`): the
//! server under test is the one a TypeScript user gets. The project
//! has no native handlers, so the server's ordinary per-operation fork
//! sends every request to the sidecar. Its tables are the
//! example's too, made by its project file in each test's database.

const std = @import("std");

/// Where the project compiled into this binary finds the framework
/// (it imports this file as `host`).
pub const tiger_web = @import("tiger_web.zig");

pub const std_options: std.Options = .{
    .log_level = .err,
};

// =====================================================================
// Tests
// =====================================================================

test {
    std.testing.log_level = .err;
}

comptime {
    _ = @import("sim_sidecar_lifecycle.zig");
    _ = @import("sim_sidecar_round_trips.zig");
    _ = @import("sim_sidecar_concurrency.zig");
    _ = @import("sim_sidecar_answers.zig");
    _ = @import("sim_sidecar_workers.zig");
    _ = @import("sim_sidecar_native.zig");
    _ = @import("sim_sidecar_sql_values.zig");
    _ = @import("sim_sidecar_cron.zig");
    _ = @import("sim_sidecar_sessions.zig");
    _ = @import("sim_sidecar_streams.zig");
    _ = @import("sim_sidecar_failures.zig");
    _ = @import("sim_sidecar_calls.zig");
    _ = @import("sim_sidecar_random.zig");
    _ = @import("sim_sidecar_mutation_time.zig");
    _ = @import("sim_sidecar_engine.zig");
    _ = @import("sim_sidecar_files.zig");
    _ = @import("sim_os.zig");
}
