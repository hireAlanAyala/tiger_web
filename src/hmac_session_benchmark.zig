//! HMAC-SHA256 session-cookie verify primitive benchmark.
//!
//! **Port:** `cp` of TigerBeetle's `src/vsr/checksum_benchmark.zig`,
//! trimmed. Diff against TB's file is the audit trail.
//!
//! **Edits vs TB's original:**
//!
//!   - Import paths rewritten for our layout (principled).
//!   - Kernel: `checksum(blob)` → `auth.verify_cookie(cookie, key)`
//!     (principled — our domain).
//!   - `cache_line_size` + arena + `alignedAlloc` removed (principled
//!     — cookie is stack-allocated, fixed length).
//!   - `blob_size` parameter removed (principled — cookie is
//!     fixed-length by auth protocol, `auth.cookie_value_max = 147`).
//!   - `KiB`/`MiB` removed (same reason).
//!   - Counter `u128` → `u64` sum (principled).
//!   - Report format per DR-2.
//!   - Pair-assertions added (flaw fix — TIGER_STYLE golden rule):
//!     positive round-trip recovers `visitor` + `user`; negative
//!     tampered cookie (flipped bit in HMAC tail) returns `null`.
//!     The negative check is the security property — if verify
//!     ever accepts tampered cookies, throughput is irrelevant.
//!   - `bench.assert_budget` call (flaw fix — documented in
//!     `framework/bench.zig`).
//!   - A second kernel, `revocations_check` (ours): the check every
//!     signed-in request makes after the verify, against a full cache
//!     of `constants.revocations_cache_max` cutoffs for a user with no
//!     entry, the longest scan (`framework/revocations.zig`).
//!
//! **External commitment:** cookie wire format (147 bytes) is
//! user-visible. Changing it invalidates every active session.
//!
//! **Actionability:** if ns/call rises >20%, check `HmacSha256`
//! stdlib changes or cookie format growth. If the positive
//! pair-assertion fires, cookie schema drifted — every session
//! invalidates. If the *negative* pair-assertion fires, verify is
//! accepting tampered input — security regression, not performance.
//! If ns/call drops sharply without a known optimization, verify
//! a step wasn't removed (e.g., `timingSafeEql` replaced with a
//! non-constant-time compare).
//!
//! **Budget:** `docs/internal/benchmark-budgets.md#hmac_session_benchmarkzig`
//! holds the 3-run calibration. Phase F regenerates on `ubuntu-22.04`.

const std = @import("std");

/// Where the project compiled into this binary finds the framework
/// (it imports this file as `host`).
pub const tiger_web = @import("tiger_web.zig");
const assert = std.debug.assert;

const auth = @import("framework/auth.zig");
const constants = @import("framework/constants.zig");
const revocations = @import("framework/revocations.zig");

const stdx = @import("stdx");

const Bench = @import("framework/bench.zig");

const repetitions = 35;

// Budget — see docs/internal/benchmark-budgets.md.
const budget_ns_smoke_max: stdx.Duration = .{ .ns = 30_000 };
const budget_revocations_ns_smoke_max: stdx.Duration = .{ .ns = 6_000 };

// Fixed test key. Not a secret.
const bench_key: *const [auth.key_length]u8 = "tiger-web-bench-hmac-key-0123456";

test "benchmark: hmac_session" {
    var bench: Bench = .init();
    defer bench.deinit();

    var prng = stdx.PRNG.from_seed(bench.seed);
    // A signed-in cookie: the visitor is never zero (`sign_cookie`).
    const identity: auth.CookieIdentity = .{
        .visitor = prng.int(u128) | 1,
        .user = prng.int(u128) | 1,
        .issued_ms = 1_765_000_000_000,
    };

    var cookie_buffer: [auth.cookie_value_max]u8 = undefined;
    const cookie = auth.sign_cookie(&cookie_buffer, identity, bench_key);
    assert(cookie.len == auth.cookie_value_max);

    // Pair-assertion — positive: sign → verify round-trip.
    {
        const round_trip = auth.verify_cookie(cookie, bench_key) orelse
            std.debug.panic("hmac_session: sign/verify round-trip returned null", .{});
        assert(round_trip.visitor == identity.visitor);
        assert(round_trip.user == identity.user);
        assert(round_trip.issued_ms == identity.issued_ms);
    }

    // Pair-assertion — negative: tampered cookie (1-bit flip in HMAC
    // tail) must return null.
    {
        var tampered: [auth.cookie_value_max]u8 = cookie_buffer;
        tampered[100] ^= 0x01;
        if (auth.verify_cookie(&tampered, bench_key) != null) {
            std.debug.panic("hmac_session: tampered cookie accepted", .{});
        }
    }

    var duration_samples: [repetitions]stdx.Duration = undefined;
    var verify_counter_sum: u64 = 0;

    for (&duration_samples) |*duration| {
        bench.start();
        const result = auth.verify_cookie(cookie, bench_key);
        duration.* = bench.stop();
        if (result) |r| verify_counter_sum +%= @truncate(r.user);
    }

    const result = bench.estimate(&duration_samples);

    bench.report("verify_counter {x:0>16}", .{verify_counter_sum});
    bench.report("hmac_session = {d} ns", .{result.ns});
    bench.assert_budget(result, budget_ns_smoke_max, "hmac_session");
}

test "benchmark: revocations_check" {
    var bench: Bench = .init();
    defer bench.deinit();

    var prng = stdx.PRNG.from_seed(bench.seed);
    // A full cache, newest first, a millisecond apart, above the floor.
    const issued_ms: i64 = 1_765_000_000_000;
    var newest: [constants.revocations_cache_max]revocations.Cutoff = undefined;
    for (&newest, 0..) |*cutoff, index| {
        cutoff.* = .{
            .user = prng.int(u128) | 1,
            .before_ms = issued_ms - @as(i64, @intCast(index)) - 1,
        };
    }
    const cache = revocations.Revocations.init(&newest, newest[newest.len - 1].before_ms - 1);
    assert(cache.count == constants.revocations_cache_max);

    // Pair-assertions: a cached user's cookie at its cutoff is revoked;
    // a user with no entry, issued after the floor, is valid.
    const user_absent = prng.int(u128) | 1;
    assert(cache.check(newest[0].user, newest[0].before_ms) == .revoked);
    assert(cache.check(user_absent, issued_ms) == .valid);

    var duration_samples: [repetitions]stdx.Duration = undefined;
    var valid_count: u64 = 0;
    for (&duration_samples) |*duration| {
        bench.start();
        const check = cache.check(user_absent, issued_ms);
        duration.* = bench.stop();
        if (check == .valid) valid_count += 1;
    }
    assert(valid_count == repetitions);

    const result = bench.estimate(&duration_samples);

    bench.report("revocations_check = {d} ns", .{result.ns});
    bench.assert_budget(result, budget_revocations_ns_smoke_max, "revocations_check");
}
