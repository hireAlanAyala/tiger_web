//! The seeded tests from many seeds, on a schedule
//! (.github/workflows/seeds.yml).
//!
//! `zig build test`, `test-sidecar` and `unit-test` draw their random
//! numbers from one seed, `std.testing.random_seed`, new at each run. A
//! failure one seed in seven meets was on main for some time that way
//! (2026-12-24), found by whoever's gates ran next. This runs the same
//! binaries again and again, each from a seed of its own, until its time
//! is up, and says each seed that failed and the command that runs it
//! again.
//!
//! The fuzzers are the CFO's (`cfo.zig`): they take a seed as an
//! argument and are run by it one at a time. A test binary is another
//! thing to run and to run again, and the CFO runs only where somebody
//! started it.
//!
//! Usage:
//!   zig build scripts -- seeds
//!   zig build scripts -- seeds --budget=5m --only=sim
//!   zig build scripts -- seeds --runs=300 --only=sidecar

const std = @import("std");
const assert = std.debug.assert;

const stdx = @import("stdx");
const Shell = @import("../shell.zig");

const log = std.log;

pub const CLIArgs = struct {
    /// No run is started after this long; those that run then end.
    budget: stdx.Duration = .minutes(30),
    /// The most runs of each binary: null, as many as the time allows.
    runs: ?u32 = null,
    only: ?Tests = null,
    /// Runs at once: null, one for each processor.
    concurrency: ?u32 = null,
};

/// The test binaries `zig build seeds-build` puts in zig-out/bin, by the
/// build step that runs each one's tests once.
const Tests = enum {
    sim,
    sidecar,
    unit,
    stdx,

    fn executable(tests: Tests) []const u8 {
        return switch (tests) {
            .sim => "./zig-out/bin/tiger-sim-test",
            .sidecar => "./zig-out/bin/tiger-sim-sidecar-test",
            .unit => "./zig-out/bin/tiger-unit-test",
            .stdx => "./zig-out/bin/tiger-stdx-test",
        };
    }

    fn step(tests: Tests) []const u8 {
        return switch (tests) {
            .sim => "test",
            .sidecar => "test-sidecar",
            .unit, .stdx => "unit-test",
        };
    }
};

/// How the tests are built: with safety on, as a server is, and the
/// checks a Debug build makes (`constants.verify`). The simulation runs
/// six times as many seeds in a minute as in Debug, which the gates run.
const build_flags = "--release=safe -Dconfig_verify=true";

/// One run that takes longer is killed, and has failed: a test that
/// hangs from some seed is found too. The slowest binary takes about
/// 20 seconds.
const run_timeout: stdx.Duration = .minutes(10);

/// A binary that has failed this often is run no more: the seeds that
/// are printed are enough to look at, and the time is the others'.
const failures_max = 10;

const concurrency_max = 64;

const Progress = struct {
    runs: u32 = 0,
    running: u32 = 0,
    /// Of the runs that have ended.
    time_ns: u64 = 0,
    failures: [failures_max + concurrency_max]u32 = undefined,
    failures_count: u32 = 0,

    /// What it has been given, the runs that have not ended taken as
    /// long as those that have.
    fn given_ns(progress: *const Progress) u64 {
        const ended = progress.runs - progress.running;
        if (ended == 0) return progress.running;
        return progress.time_ns + progress.running * (progress.time_ns / ended);
    }
};

const Sweep = struct {
    args: CLIArgs,
    gpa: std.mem.Allocator,
    timer: std.time.Timer,
    mutex: std.Thread.Mutex = .{},
    progress: std.EnumArray(Tests, Progress) = .initFill(.{}),
    /// The sweep itself could not run a test: not a seed that failed.
    broken: ?anyerror = null,

    /// The tests to run next: of those that may, the ones given the
    /// least time so far, so that each has an equal share whatever one
    /// run of it takes. Null when there is nothing more to start.
    fn next(sweep: *Sweep) ?Tests {
        sweep.mutex.lock();
        defer sweep.mutex.unlock();

        if (sweep.broken != null) return null;
        if (sweep.timer.read() >= sweep.args.budget.ns) return null;
        var best: ?Tests = null;
        for (std.enums.values(Tests)) |tests| {
            if (sweep.args.only) |only| if (only != tests) continue;
            const progress = sweep.progress.getPtr(tests);
            if (sweep.args.runs) |runs| if (progress.runs >= runs) continue;
            if (progress.failures_count >= failures_max) continue;
            if (best) |found| {
                if (sweep.progress.getPtr(found).given_ns() <= progress.given_ns()) continue;
            }
            best = tests;
        }
        const chosen = best orelse return null;
        sweep.progress.getPtr(chosen).runs += 1;
        sweep.progress.getPtr(chosen).running += 1;
        return chosen;
    }

    fn ended(sweep: *Sweep, tests: Tests, seed: u32, time_ns: u64, failed: bool) void {
        sweep.mutex.lock();
        defer sweep.mutex.unlock();

        const progress = sweep.progress.getPtr(tests);
        assert(progress.running > 0);
        progress.running -= 1;
        progress.time_ns += time_ns;
        if (!failed) return;
        progress.failures[progress.failures_count] = seed;
        progress.failures_count += 1;
        log.err("{s}: seed 0x{x} failed. Run it again: ./zig/zig build {s} " ++ build_flags ++
            " --seed 0x{x}", .{
            @tagName(tests), seed, tests.step(), seed,
        });
    }

    fn work(sweep: *Sweep) void {
        sweep.work_fallible() catch |err| {
            sweep.mutex.lock();
            defer sweep.mutex.unlock();

            sweep.broken = err;
        };
    }

    fn work_fallible(sweep: *Sweep) !void {
        // Its own: a shell is not made for two threads.
        const shell = try Shell.create(sweep.gpa);
        defer shell.destroy();

        // As the build gives it to the tests it runs.
        try shell.env.put("ZIG_EXE", shell.zig_exe.?);
        while (sweep.next()) |tests| {
            const seed = std.crypto.random.int(u32);
            var timer = try std.time.Timer.start();
            // It prints what a run that failed said.
            const failed = if (shell.exec_options(
                .{ .timeout = run_timeout },
                "{executable} --seed=0x{seed}",
                .{ .executable = tests.executable(), .seed = try shell.fmt("{x}", .{seed}) },
            )) false else |err| switch (err) {
                error.ExecNonZeroExitStatus, error.ExecFailed, error.ExecTimeout => true,
                else => return err,
            };
            sweep.ended(tests, seed, timer.read(), failed);
        }
    }
};

pub fn main(shell: *Shell, gpa: std.mem.Allocator, cli_args: CLIArgs) !void {
    // Not the sweep's time: a first build takes minutes.
    try shell.exec_zig_options(
        .{ .timeout = .minutes(30) },
        "build seeds-build " ++ build_flags,
        .{},
    );

    const processors: u32 = @intCast(try std.Thread.getCpuCount());
    const concurrency = @min(cli_args.concurrency orelse processors, concurrency_max);
    if (concurrency == 0) {
        log.err("--concurrency: at least 1", .{});
        return error.NoConcurrency;
    }

    var sweep: Sweep = .{ .args = cli_args, .gpa = gpa, .timer = try std.time.Timer.start() };
    var threads: [concurrency_max]std.Thread = undefined;
    for (threads[0..concurrency]) |*thread| {
        thread.* = try std.Thread.spawn(.{}, Sweep.work, .{&sweep});
    }
    for (threads[0..concurrency]) |thread| thread.join();
    if (sweep.broken) |err| return err;
    try report(shell, &sweep);
}

/// What was run and what failed. An error when anything did.
fn report(shell: *Shell, sweep: *Sweep) !void {
    var failures: u32 = 0;
    var runs: u32 = 0;
    for (std.enums.values(Tests)) |tests| {
        const progress = sweep.progress.getPtr(tests);
        assert(progress.running == 0);
        if (progress.runs == 0) continue;
        runs += progress.runs;
        failures += progress.failures_count;
        shell.echo("{s}: {d} seeds, {d} failed, {d} ms each", .{
            @tagName(tests),
            progress.runs,
            progress.failures_count,
            progress.time_ns / progress.runs / std.time.ns_per_ms,
        });
        for (progress.failures[0..progress.failures_count]) |seed| {
            shell.echo("  ./zig/zig build {s} " ++ build_flags ++ " --seed 0x{x}", .{
                tests.step(), seed,
            });
        }
    }
    // A sweep that ran nothing has proved nothing.
    if (runs == 0) return error.NothingRun;
    if (failures > 0) return error.SeedsFailed;
}
