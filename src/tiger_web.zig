//! tiger-web public module root.
//!
//! Mirrors TigerBeetle's `src/vsr.zig` pattern: a single module file
//! that re-exports the public API surface. Other binaries (the
//! CLI at root) import via `@import("tiger_web").X` rather
//! than reaching into individual files via relative paths.
//!
//! TB's `src/vsr.zig` line 7: *"vsr.zig is the root of a zig package,
//! reexport all public APIs. Note that we don't promise any stability
//! of these interfaces yet."* Same disclaimer applies here.

pub const main = @import("main.zig");
pub const scanner = @import("annotation_scanner.zig");

// What a project's Zig code is written against: the handler interface,
// the types the framework binds for the project (`app`), and the
// pieces a handler or a project's own tests name directly. A project
// reaches this file through the binary it is compiled into, never by
// path (docs/internal/decision-project-compile.md).
pub const app = @import("app.zig");
pub const state_machine = @import("state_machine.zig");
pub const storage = @import("framework/storage.zig");
pub const handler = @import("framework/handler.zig");
pub const worker = @import("framework/worker.zig");
pub const html = @import("framework/html.zig");
pub const http = @import("framework/http.zig");
pub const io = @import("framework/io.zig");
pub const http_response = @import("framework/http_response.zig");
pub const message = @import("framework/message.zig");
pub const parse = @import("framework/parse.zig");
pub const protocol = @import("framework/protocol.zig");
pub const vectors = @import("framework/vectors.zig");
// A project's load generator tells the framework's failure page from a
// handler's page by it (`examples/ecommerce-zig/benchmark_load.zig`).
pub const failure_page = @import("framework/failure_page.zig");

// Release engineering (Phase 1+ — landed across commits 6013ea2..d6e0e7e).
// Only re-export what consumers outside the framework/ module actually use;
// internal-to-multiversion symbols stay scoped to framework/multiversion.zig.
// Add more re-exports here when a real consumer outside the framework
// imports them. Auditors should be able to grep `tiger_web.X` for every
// public symbol and find a real call site.
const multiversion = @import("framework/multiversion.zig");
pub const Release = multiversion.Release;
pub const ReleaseTriple = multiversion.ReleaseTriple;

// ---------------------------------------------------------------------------
// Timeout primitive — cp from tigerbeetle@5d934474:src/vsr.zig:708-861.
// ---------------------------------------------------------------------------
//
// Phase 2 of docs/plans/release.md (Roadmap v1 Phase 1). Boundary cp for the
// dependency surfaced in phase-0-namespace-map.md: framework/multiversion.zig
// imports `Timeout`, which lives in TB's vsr.zig hub. TigerWeb's analog is
// this file (tiger_web.zig). Same shape: hub + primitives.
//
// Cp scope (verbatim from TB):
//   - Timeout struct (vsr.zig:708-827)
//   - exponential_backoff_with_jitter helper (vsr.zig:830-861)
//
// Backoff/RTT constants used by Timeout live in framework/constants.zig
// (cp'd in same Phase 2 commit per phase-0-namespace-map.md).
//
// Used by: framework/multiversion.zig (MultiversionOS poll loop).

const std = @import("std");
const stdx = @import("stdx");
const assert = std.debug.assert;
const log = std.log.scoped(.tiger_web);
const constants = @import("framework/constants.zig");

pub const Timeout = struct {
    name: []const u8,
    id: u128,
    after: u64,
    after_dynamic: ?u64 = null, // null iff !ticking
    attempts: u8 = 0,
    rtt: u64 = constants.rtt_ticks,
    rtt_multiple: u8 = constants.rtt_multiple,
    ticks: u64 = 0,
    ticking: bool = false,

    /// Increments the attempts counter and resets the timeout with exponential backoff and jitter.
    /// Allows the attempts counter to wrap from time to time.
    /// The overflow period is kept short to surface any related bugs sooner rather than later.
    /// We do not saturate the counter as this would cause round-robin retries to get stuck.
    pub fn backoff(self: *Timeout, prng: *stdx.PRNG) void {
        assert(self.ticking);

        self.ticks = 0;
        self.attempts +%= 1;

        log.debug("{}: {s} backing off", .{ self.id, self.name });
        self.set_after_for_rtt_and_attempts(prng);
    }

    /// It's important to check that when fired() is acted on that the timeout is stopped/started,
    /// otherwise further ticks around the event loop may trigger a thundering herd of messages.
    pub fn fired(self: *const Timeout) bool {
        if (self.ticking and self.ticks >= self.after_dynamic.?) {
            log.debug("{}: {s} fired", .{ self.id, self.name });
            if (self.ticks > self.after_dynamic.?) {
                log.err("{}: {s} is firing every tick", .{ self.id, self.name });
                @panic("timeout was not reset correctly");
            }
            return true;
        } else {
            return false;
        }
    }

    pub fn reset(self: *Timeout) void {
        self.attempts = 0;
        self.ticks = 0;
        assert(self.ticking);
        // TODO Use self.prng to adjust for rtt and attempts.
        log.debug("{}: {s} reset", .{ self.id, self.name });
    }

    /// Sets the value of `after` as a function of `rtt` and `attempts`.
    /// Adds exponential backoff and jitter.
    /// May be called only after a timeout has been stopped or reset, to prevent backward jumps.
    fn set_after_for_rtt_and_attempts(self: *Timeout, prng: *stdx.PRNG) void {
        // If `after` is reduced by this function to less than `ticks`, then `fired()` will panic:
        assert(self.ticks == 0);
        assert(self.rtt > 0);

        const after = (self.rtt * self.rtt_multiple) + exponential_backoff_with_jitter(
            prng,
            constants.backoff_min_ticks,
            constants.backoff_max_ticks,
            self.attempts,
        );

        // TODO Clamp `after` to min/max tick bounds for timeout.

        log.debug("{}: {s} after={}..{} (rtt={} min={} max={} attempts={})", .{
            self.id,
            self.name,
            self.after_dynamic.?,
            after,
            self.rtt,
            constants.backoff_min_ticks,
            constants.backoff_max_ticks,
            self.attempts,
        });

        self.after_dynamic = after;
        assert(self.after_dynamic.? > 0);
    }

    pub fn set_rtt_ns(self: *Timeout, rtt_ns: u64) void {
        assert(self.rtt > 0);

        const rtt_ms = @divFloor(rtt_ns, std.time.ns_per_ms);
        const rtt_ticks = @max(1, @divFloor(rtt_ms, constants.tick_ms));
        const rtt_ticks_clamped = @min(rtt_ticks, constants.rtt_max_ticks);

        if (self.rtt != rtt_ticks_clamped) {
            log.debug("{}: {s} rtt={}..{}", .{
                self.id,
                self.name,
                self.rtt,
                rtt_ticks_clamped,
            });

            self.rtt = rtt_ticks_clamped;
        }
    }

    pub fn start(self: *Timeout) void {
        self.attempts = 0;
        self.after_dynamic = self.after;
        self.ticks = 0;
        self.ticking = true;
        // TODO Use self.prng to adjust for rtt and attempts.
        log.debug("{}: {s} started", .{ self.id, self.name });
    }

    pub fn stop(self: *Timeout) void {
        self.attempts = 0;
        self.after_dynamic = null;
        self.ticks = 0;
        self.ticking = false;
        log.debug("{}: {s} stopped", .{ self.id, self.name });
    }

    pub fn tick(self: *Timeout) void {
        if (self.ticking) self.ticks += 1;
    }
};

/// Calculates exponential backoff with jitter to prevent cascading failure due to thundering herds.
pub fn exponential_backoff_with_jitter(
    prng: *stdx.PRNG,
    min: u64,
    max: u64,
    attempt: u64,
) u64 {
    assert(max > min);

    // Do not use `@truncate(u6, attempt)` since that only discards the high bits:
    // We want a saturating exponent here instead.
    const exponent: u6 = @intCast(@min(std.math.maxInt(u6), attempt));

    // A "1" shifted left gives any power of two:
    // 1<<0 = 1, 1<<1 = 2, 1<<2 = 4, 1<<3 = 8
    const power = std.math.shlExact(u128, 1, exponent) catch unreachable; // Do not truncate.

    // Ensure that `backoff` is calculated correctly when min is 0, taking `@max(1, min)`.
    // Otherwise, the final result will always be 0. This was an actual bug we encountered.
    const min_non_zero = @max(1, min);
    assert(min_non_zero > 0);
    assert(power > 0);

    // Calculate the capped exponential backoff component, `min(range, min * 2 ^ attempt)`:
    const backoff = @min(max - min, min_non_zero * power);
    const jitter = prng.int_inclusive(u64, backoff);

    const result: u64 = @intCast(min + jitter);
    assert(result >= min);
    assert(result <= max);

    return result;
}
