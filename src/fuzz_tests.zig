//! Fuzz test dispatcher — single binary routing to all fuzzers.
//!
//! Matches TigerBeetle's fuzz_tests.zig pattern: one binary, subcommand
//! selects the fuzzer, --seed and --events-max are common flags.
//!
//! Usage:
//!   zig build fuzz -- state_machine 12345               # specific seed
//!   zig build fuzz -- --events-max=100000 state_machine  # with options
//!   zig build fuzz -- state_machine                     # random seed
//!   zig build fuzz -- smoke                             # all fuzzers, small event counts

const std = @import("std");

/// Where the project compiled into this binary finds the framework
/// (it imports this file as `host`).
pub const tiger_web = @import("tiger_web.zig");
const assert = std.debug.assert;
const stdx = @import("stdx");
const fuzz = @import("fuzz_lib.zig");

const log = std.log.scoped(.fuzz);

/// Per-scope filtering — silence framework infrastructure, keep fuzzer
/// output. Declarative `log_scope_levels` matches TB's pattern in
/// `tigerbeetle/src/fuzz_tests.zig:24-32` (no custom `logFn`).
pub const std_options: std.Options = .{
    .log_level = .info,
    .log_scope_levels = &[_]std.log.ScopeLevel{
        .{ .scope = .server, .level = .err },
        .{ .scope = .connection, .level = .err },
        .{ .scope = .storage, .level = .err },
        .{ .scope = .wal, .level = .err },
        .{ .scope = .io, .level = .err },
        .{ .scope = .tracer, .level = .err },
        .{ .scope = .app, .level = .err },
    },
};

// Real-fuzzer set lives in `fuzzers.zig` (single source of truth shared
// with cfo.zig + devhub.zig). The two synthetic entries below — `canary`
// and `smoke` — only exist in this dispatcher: canary always fails on
// some seeds (tests CI failure handling), smoke is the aggregate runner.
const fuzzer_registry = @import("fuzzers.zig");

const Fuzzers = .{
    .state_machine = @import("fuzz.zig"),
    .replay = @import("replay_fuzz.zig"),
    .wal_recovery = @import("wal_recovery_fuzz.zig"),
    .message_bus = @import("message_bus_fuzz.zig"),
    .row_format = @import("row_format_fuzz.zig"),
    .worker_dispatch = @import("worker_dispatch_fuzz.zig"),
    .codec = @import("codec_fuzz.zig"),
    .render = @import("render_fuzz.zig"),
    // A fuzzer that intentionally fails, to test fuzzing infrastructure itself
    .canary = {},
    // Quickly run all fuzzers as a smoke test
    .smoke = {},
};

// Comptime: every name in `fuzzers.zig` must have a matching field
// here. Catches drift if `fuzzers.zig` adds a new entry without the
// `@import` line above (would otherwise compile-fail later in main_smoke).
comptime {
    for (fuzzer_registry.names) |name| {
        if (!@hasField(@TypeOf(Fuzzers), name)) {
            @compileError("fuzzers.zig lists '" ++ name ++
                "' but fuzz_tests.zig:Fuzzers has no matching @import");
        }
    }
}

const FuzzersEnum = std.meta.FieldEnum(@TypeOf(Fuzzers));

const CLIArgs = struct {
    events_max: ?usize = null,

    @"--": void,
    fuzzer: FuzzersEnum,
    seed: ?u64 = null,
};

pub fn main() !void {
    fuzz.limit_ram();

    var gpa_allocator: std.heap.GeneralPurposeAllocator(.{}) = .{};
    // Disable "hint" argument for mmap call, which was observed to cause stack overflow.
    // See https://ziggit.dev/t/stack-probe-puzzle/10291/3 for the full story.
    // Verbatim from TB `src/fuzz_tests.zig:73-98`.
    gpa_allocator.backing_allocator = .{
        .ptr = std.heap.page_allocator.ptr,
        .vtable = &comptime .{
            .alloc = struct {
                fn alloc(
                    ctx: *anyopaque,
                    len: usize,
                    ptr_align: std.mem.Alignment,
                    ret_addr: usize,
                ) ?[*]u8 {
                    @atomicStore(
                        @TypeOf(std.heap.next_mmap_addr_hint),
                        &std.heap.next_mmap_addr_hint,
                        null,
                        .monotonic,
                    );
                    return std.heap.page_allocator.vtable.alloc(ctx, len, ptr_align, ret_addr);
                }
            }.alloc,
            .remap = std.heap.page_allocator.vtable.remap,
            .resize = std.heap.page_allocator.vtable.resize,
            .free = std.heap.page_allocator.vtable.free,
        },
    };
    const gpa = gpa_allocator.allocator();
    defer {
        // Leak detection — catches fuzzers that allocate without freeing.
        if (gpa_allocator.deinit() == .leak) @panic("memory leak detected in fuzzer");
    }

    var args = std.process.args();
    const cli_args = stdx.flags(&args, CLIArgs);

    switch (cli_args.fuzzer) {
        .smoke => {
            assert(cli_args.seed == null);
            assert(cli_args.events_max == null);
            try main_smoke(gpa);
        },
        else => try main_single(gpa, cli_args),
    }
}

fn main_smoke(gpa: std.mem.Allocator) !void {
    var timer_all = try std.time.Timer.start();
    inline for (comptime std.enums.values(FuzzersEnum)) |fuzzer| {
        const events_max: ?usize = switch (fuzzer) {
            .smoke => continue,
            .canary => continue,
            .state_machine => 10_000,
            .replay => 5_000,
            .wal_recovery => 1_000,
            .message_bus => 10_000,
            .row_format => 10_000,
            .worker_dispatch => 10_000,
            .codec => 10_000,
            .render => 10_000,
        };

        var timer_single = try std.time.Timer.start();
        try @field(Fuzzers, @tagName(fuzzer)).main(gpa, .{
            .seed = 123,
            .events_max = events_max,
        });
        const fuzz_duration = timer_single.lap();
        if (fuzz_duration > 10 * std.time.ns_per_s) {
            log.err("fuzzer too slow for smoke mode: " ++ @tagName(fuzzer) ++ " {}", .{
                std.fmt.fmtDuration(fuzz_duration),
            });
        }
    }

    log.info("done in {}", .{std.fmt.fmtDuration(timer_all.lap())});
}

fn main_single(gpa: std.mem.Allocator, cli_args: CLIArgs) !void {
    assert(cli_args.fuzzer != .smoke);

    const seed = cli_args.seed orelse std.crypto.random.int(u64);
    log.info("Fuzz seed = {}", .{seed});

    var timer = try std.time.Timer.start();
    switch (cli_args.fuzzer) {
        .smoke => unreachable,
        .canary => {
            // Intentionally fails ~1% of seeds. Tests fuzzing infrastructure
            // (CI failure handling, seed reporting). Matches TB's canary.
            if (seed % 100 == 0) {
                std.process.exit(1);
            }
        },
        inline else => |fuzzer| try @field(Fuzzers, @tagName(fuzzer)).main(gpa, .{
            .seed = seed,
            .events_max = cli_args.events_max,
        }),
    }
    log.info("done in {}", .{std.fmt.fmtDuration(timer.lap())});
}
