//! Dispatch indirection cost benchmark — measures the per-call overhead
//! of runtime polymorphism (function pointer or tagged-union dispatch)
//! vs comptime monomorphization (direct call, compiler-inlined).
//!
//! **Why this exists:** the binary-merge architectural decision (Path A:
//! one binary, runtime-selected dispatch; vs Path C: comptime split,
//! per-deployment binary) hinges on whether replacing the comptime
//! handler dispatch with a runtime indirection costs measurable
//! throughput. This benchmark answers that without speculation.
//!
//! Three variants per run, same handler body each:
//!
//!   - **Direct:** comptime-known function. Compiler inlines or directly
//!     calls. Reference baseline.
//!   - **Indirect:** function pointer initialized at startup, called via
//!     pointer. Prevented from devirtualization via `@volatileCast` so
//!     the compiler can't fold the pointer back into a direct call.
//!   - **Tagged union:** switch on a runtime enum (also volatile-loaded)
//!     to pick the function. Always picks the same arm, but the branch
//!     is real.
//!
//! Decision criteria:
//!
//!   - direct vs indirect delta < 5 ns/op:  Path A is safe; the cost is
//!     below per-request budget noise at our scale.
//!   - delta 5–20 ns/op:                    Path A acceptable but
//!     measurable; document the cost.
//!   - delta > 20 ns/op:                    real cost; reconsider —
//!     Path C (comptime split) preserves more inlining opportunity.
//!
//! **External commitment:** none. This benchmark guides an architecture
//! decision; nothing else depends on its output format.
//!
//! **Actionability:** if direct vs indirect delta > 20 ns, inspect the
//! generated assembly with `zig build-obj -O ReleaseSafe -femit-asm`
//! and confirm the indirect call really did inhibit inlining (not some
//! other effect). The kernel work is intentionally trivial so the
//! delta is dominated by call overhead, not body work.
//!
//! **Budget:** not tracked in `docs/internal/benchmark-budgets.md` —
//! this is a one-shot measurement for an architectural decision, not
//! a regression gate.

const std = @import("std");
const stdx = @import("stdx");

const Bench = @import("framework/bench.zig");

const repetitions = 35;

/// Trivial handler body — just enough work to prevent the compiler
/// from optimizing the call away entirely. Operations match the shape
/// of a real handler dispatch (read input, compute, return) without
/// SQL or rendering overhead.
fn handle_native(ctx: *Context) u64 {
    return ctx.input *% 0x9E3779B97F4A7C15 +% ctx.salt;
}

fn handle_sidecar_stub(ctx: *Context) u64 {
    // Same shape as native but a different constant — confirms the
    // compiler isn't merging the two functions into one.
    return ctx.input *% 0xBF58476D1CE4E5B9 +% ctx.salt;
}

const Context = struct {
    input: u64,
    salt: u64,
};

/// Tagged-union dispatch — what Path A's runtime selection looks like.
const RuntimeKind = enum(u8) { native, sidecar };

/// Volatile-load barrier. Reads through this prevent the compiler from
/// const-folding the value back into the call site, which would
/// eliminate the indirection we're trying to measure.
fn volatile_load(comptime T: type, ptr: *const T) T {
    return @as(*const volatile T, @ptrCast(ptr)).*;
}

/// Black-hole that prevents the compiler from eliding the value's
/// computation. Inline asm with the value as a memory operand forces
/// the optimizer to materialize it.
fn consume(value: anytype) void {
    asm volatile (""
        :
        : [value] "r" (value),
        : "memory");
}

test "benchmark: dispatch_indirection" {
    // Pair-assertion — positive: each variant produces deterministic
    // output for the same input. Catches the case where the compiler
    // inlines + folds something we didn't expect.
    var ctx_check: Context = .{ .input = 0xDEADBEEF, .salt = 0x12345678 };
    const expected_native = handle_native(&ctx_check);
    const expected_sidecar = handle_sidecar_stub(&ctx_check);
    if (expected_native == expected_sidecar) {
        std.debug.panic(
            "dispatch_indirection: handlers collapsed to same function (compiler merged?)",
            .{},
        );
    }

    var bench: Bench = .init();
    defer bench.deinit();

    // Iteration count — large enough to amortize bench overhead, small
    // enough to fit smoke budget. Real mode runs 50M iterations to
    // give the timer ≥10ms of work to measure (so per-call ns is
    // resolved at sub-ns granularity after division).
    const iterations = bench.parameter("iterations", 100_000, 50_000_000);

    // Function pointer + tag stored in volatile-castable locations.
    // The compiler cannot prove the value is constant once we route
    // through volatile_load, so it must emit the indirection.
    var fn_storage: *const fn (*Context) u64 = &handle_native;
    var kind_storage: RuntimeKind = .native;

    var ctx: Context = .{ .input = 1, .salt = 0xBADC0FFEE0DDF00D };

    var duration_direct: [repetitions]stdx.Duration = undefined;
    var duration_indirect: [repetitions]stdx.Duration = undefined;
    var duration_tagged: [repetitions]stdx.Duration = undefined;

    var sum_direct: u64 = 0;
    var sum_indirect: u64 = 0;
    var sum_tagged: u64 = 0;

    // ----- Direct variant -----
    for (&duration_direct) |*duration| {
        bench.start();
        var i: u64 = 0;
        while (i < iterations) : (i += 1) {
            ctx.input = i;
            const result = handle_native(&ctx);
            consume(result);
            sum_direct +%= result;
        }
        duration.* = bench.stop();
    }

    // ----- Indirect variant -----
    for (&duration_indirect) |*duration| {
        bench.start();
        var i: u64 = 0;
        while (i < iterations) : (i += 1) {
            ctx.input = i;
            const fn_ptr = volatile_load(*const fn (*Context) u64, &fn_storage);
            const result = fn_ptr(&ctx);
            consume(result);
            sum_indirect +%= result;
        }
        duration.* = bench.stop();
    }

    // ----- Tagged-union variant -----
    for (&duration_tagged) |*duration| {
        bench.start();
        var i: u64 = 0;
        while (i < iterations) : (i += 1) {
            ctx.input = i;
            const kind = volatile_load(RuntimeKind, &kind_storage);
            const result = switch (kind) {
                .native => handle_native(&ctx),
                .sidecar => handle_sidecar_stub(&ctx),
            };
            consume(result);
            sum_tagged +%= result;
        }
        duration.* = bench.stop();
    }

    const result_direct = bench.estimate(&duration_direct);
    const result_indirect = bench.estimate(&duration_indirect);
    const result_tagged = bench.estimate(&duration_tagged);

    // Pair-assertion — positive: all variants produce identical sums
    // (they all dispatch to handle_native).
    if (sum_direct != sum_indirect or sum_direct != sum_tagged) {
        std.debug.panic(
            "dispatch_indirection: variants disagree (direct={x} indirect={x} tagged={x})",
            .{ sum_direct, sum_indirect, sum_tagged },
        );
    }

    // Report picoseconds-per-call (ns * 1000 / iterations) for sub-ns
    // resolution after integer division.
    const ps_per_call_direct = @as(u64, result_direct.ns) * 1000 / iterations;
    const ps_per_call_indirect = @as(u64, result_indirect.ns) * 1000 / iterations;
    const ps_per_call_tagged = @as(u64, result_tagged.ns) * 1000 / iterations;

    bench.report("sum {x}", .{sum_direct});
    bench.report("iterations = {d}", .{iterations});
    bench.report("total_ns_direct = {d} ns", .{result_direct.ns});
    bench.report("total_ns_indirect = {d} ns", .{result_indirect.ns});
    bench.report("total_ns_tagged = {d} ns", .{result_tagged.ns});
    bench.report("dispatch_direct = {d} ps", .{ps_per_call_direct});
    bench.report("dispatch_indirect = {d} ps", .{ps_per_call_indirect});
    bench.report("dispatch_tagged = {d} ps", .{ps_per_call_tagged});

    // Delta is the architectural decision input.
    const delta_indirect = if (ps_per_call_indirect > ps_per_call_direct)
        ps_per_call_indirect - ps_per_call_direct
    else
        0;
    const delta_tagged = if (ps_per_call_tagged > ps_per_call_direct)
        ps_per_call_tagged - ps_per_call_direct
    else
        0;
    bench.report("dispatch_indirect_delta = {d} ps", .{delta_indirect});
    bench.report("dispatch_tagged_delta = {d} ps", .{delta_tagged});
}
