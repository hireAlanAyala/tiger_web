//! Cron schedule fuzzer: the schedule (`framework/cron.zig`) against a
//! model of its rules, written the plain way.
//!
//! The model keeps each cron's time as an absolute tick in 64 bits: the
//! tick it is due at, or the tick its run started. The schedule keeps
//! countdowns and ticks of 32 bits that wrap, and the run starts near
//! the wrap. After every step the two must agree: which cron runs next
//! (the one due longest, the first in table order on a tie), each one's
//! state, how long each has waited or must wait, and, when a run ends,
//! the wait it is given (the interval; doubled per failure in a row
//! after the first, up to the larger of the interval and the backoff's
//! most; the interval for a refusal for room, the failures left as they
//! were) and how long it ran.
//!
//! Each step moves time on by a random number of ticks (one, a few, or
//! up to a few intervals), then perhaps starts the cron the schedule
//! names, or ends the one running, applied, failed or refused for room.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("framework/constants.zig");
const cron = @import("framework/cron.zig");
const FuzzArgs = @import("fuzz_lib.zig").FuzzArgs;
const PRNG = @import("stdx").PRNG;

const log = std.log.scoped(.fuzz);

const Schedule = cron.Schedule;

const Model = struct {
    crons: [constants.crons_max]Cron,
    count: u8,
    running: ?u8,

    const Cron = struct {
        interval_ticks: u32,
        /// When `started` is null: the tick it is due at.
        due_at: u64,
        started: ?u64,
        failures: u32,
    };

    /// The model's own wait after a run that ended: no loop, no cap
    /// reached step by step.
    fn wait_after(c: *const Cron, outcome: cron.Outcome) u64 {
        const interval: u64 = c.interval_ticks;
        return switch (outcome) {
            .applied, .no_room => interval,
            .failed => wait: {
                const cap = @max(interval, constants.cron_backoff_max_ticks);
                const doublings = @min(c.failures - 1, 40);
                break :wait @min(cap, interval << @intCast(doublings));
            },
        };
    }

    /// The cron due longest, the first on a tie. How long is counted
    /// to the most 32 bits hold, as the schedule counts it: past that,
    /// two crons are due equally long.
    fn next(model: *const Model, now: u64) ?u8 {
        if (model.running != null) return null;
        var best: ?u8 = null;
        var best_late: u64 = 0;
        for (model.crons[0..model.count], 0..) |*c, index| {
            assert(c.started == null);
            if (c.due_at > now) continue;
            const late = late_ticks(c, now);
            if (best == null or late > best_late) {
                best = @intCast(index);
                best_late = late;
            }
        }
        return best;
    }

    fn late_ticks(c: *const Cron, now: u64) u64 {
        assert(c.due_at <= now);
        return @min(now - c.due_at, std.math.maxInt(u32));
    }
};

const Stats = struct {
    steps: u64 = 0,
    runs: u64 = 0,
    applied: u64 = 0,
    failed: u64 = 0,
    no_room: u64 = 0,
    failures_most: u32 = 0,
    capped: u64 = 0,
    ties: u64 = 0,
};

pub fn main(allocator: std.mem.Allocator, args: FuzzArgs) !void {
    _ = allocator;
    const events_max = args.events_max orelse 100_000;
    var prng = PRNG.from_seed(args.seed);
    var stats: Stats = .{};

    // Each run: a set of crons, many steps over it.
    while (stats.steps < events_max) {
        run(&prng, &stats, @min(events_max - stats.steps, 10_000));
    }
    log.info("cron fuzz: steps={d} runs={d} applied={d} failed={d} no_room={d} " ++
        "failures_most={d} capped={d} ties={d}", .{
        stats.steps,   stats.runs,          stats.applied, stats.failed,
        stats.no_room, stats.failures_most, stats.capped,  stats.ties,
    });
    if (events_max >= 10_000) {
        // The steps reached what they are for.
        assert(stats.applied > 0);
        assert(stats.failed > 0);
        assert(stats.no_room > 0);
        assert(stats.capped > 0);
        assert(stats.ties > 0);
    }
}

fn run(prng: *PRNG, stats: *Stats, steps: u64) void {
    var intervals: [constants.crons_max]u32 = undefined;
    const count = prng.range_inclusive(u8, 1, constants.crons_max);
    // Short intervals, so that runs are many; now and then any in the
    // range, and now and then all one, so that ties are many.
    const same = prng.chance(PRNG.ratio(1, 4));
    for (intervals[0..count]) |*interval| {
        interval.* = if (same and interval != &intervals[0])
            intervals[0]
        else if (prng.chance(PRNG.ratio(1, 8)))
            prng.range_inclusive(
                u32,
                constants.cron_interval_min_ticks,
                constants.cron_interval_max_ticks,
            )
        else
            constants.cron_interval_min_ticks * prng.range_inclusive(u32, 1, 30);
    }

    // The first tick is near the wrap, now and then: the schedule's
    // ticks wrap there, and the model's do not.
    const tick_first: u32 = if (prng.boolean())
        std.math.maxInt(u32) - prng.int_inclusive(u32, 100_000)
    else
        prng.int(u32);
    var now: u64 = tick_first;
    var schedule = Schedule.init(intervals[0..count], tick_first);
    var model: Model = .{ .crons = undefined, .count = count, .running = null };
    for (model.crons[0..count], intervals[0..count]) |*c, interval| {
        c.* = .{ .interval_ticks = interval, .due_at = now, .started = null, .failures = 0 };
    }
    agree(&schedule, &model, now);

    const finish_ratio = PRNG.ratio(prng.range_inclusive(u64, 1, 10), 10);
    const start_ratio = PRNG.ratio(prng.range_inclusive(u64, 1, 10), 10);
    var interval_least: u32 = std.math.maxInt(u32);
    for (intervals[0..count]) |interval| interval_least = @min(interval_least, interval);

    for (0..steps) |_| {
        stats.steps += 1;
        const elapsed: u32 = switch (prng.int_inclusive(u8, 3)) {
            0 => 1,
            1 => prng.range_inclusive(u32, 1, 100),
            2 => prng.range_inclusive(u32, 1, interval_least),
            3 => prng.range_inclusive(u32, 1, 4 * interval_least),
            else => unreachable,
        };
        now += elapsed;
        const tick: u32 = @truncate(now);
        schedule.advance(tick);
        agree(&schedule, &model, now);

        if (model.running) |index| {
            // One at a time: none is named while one runs, however many
            // are due.
            assert(schedule.next(tick) == null);
            if (prng.chance(finish_ratio)) step_finish(prng, stats, &schedule, &model, index, now);
        } else {
            const expected = model.next(now);
            const named = schedule.next(tick);
            assert(named == expected);
            if (named) |index| {
                if (tie(&model, now, index)) stats.ties += 1;
                if (prng.chance(start_ratio)) {
                    schedule.start(index, tick);
                    model.crons[index].started = now;
                    model.running = index;
                    stats.runs += 1;
                }
            }
        }
        agree(&schedule, &model, now);
    }
}

/// Another cron due as long as the one named: the table's order chose.
fn tie(model: *const Model, now: u64, index: u8) bool {
    for (model.crons[0..model.count], 0..) |*c, other| {
        if (other == index or c.due_at > now) continue;
        if (Model.late_ticks(c, now) == Model.late_ticks(&model.crons[index], now)) return true;
    }
    return false;
}

fn step_finish(
    prng: *PRNG,
    stats: *Stats,
    schedule: *Schedule,
    model: *Model,
    index: u8,
    now: u64,
) void {
    const outcome = prng.enum_weighted(cron.Outcome, .{
        .applied = 4,
        .failed = 4,
        .no_room = 1,
    });
    const c = &model.crons[index];
    switch (outcome) {
        .applied => {
            c.failures = 0;
            stats.applied += 1;
        },
        .failed => {
            c.failures += 1;
            stats.failed += 1;
        },
        .no_room => stats.no_room += 1,
    }
    stats.failures_most = @max(stats.failures_most, c.failures);
    const wait = Model.wait_after(c, outcome);
    if (outcome == .failed and wait == @max(c.interval_ticks, constants.cron_backoff_max_ticks) and
        wait > c.interval_ticks) stats.capped += 1;

    const finished = schedule.finish(index, @truncate(now), outcome);
    assert(finished.wait_ticks == wait);
    assert(finished.failures == c.failures);
    assert(finished.duration_ticks == now - c.started.?);
    c.started = null;
    c.due_at = now + wait;
    model.running = null;
}

/// Each cron's state in the schedule is the model's, now.
fn agree(schedule: *const Schedule, model: *const Model, now: u64) void {
    schedule.invariants();
    assert(schedule.count == model.count);
    assert(schedule.running == model.running);
    for (schedule.entries[0..schedule.count], model.crons[0..model.count]) |*entry, *c| {
        assert(entry.interval_ticks == c.interval_ticks);
        assert(entry.failures == c.failures);
        if (c.started) |started| {
            assert(entry.state == .running);
            assert(entry.started_tick == @as(u32, @truncate(started)));
        } else if (c.due_at > now) {
            assert(entry.state == .waiting);
            assert(entry.wait_ticks == c.due_at - now);
        } else {
            assert(entry.state == .due);
            assert(entry.late_ticks == Model.late_ticks(c, now));
        }
    }
}
