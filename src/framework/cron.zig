//! The schedule of a project's crons: which cron the server runs next,
//! and when, from how each run ended. A pure state machine: no IO, no
//! clock, no project types. It is given each cron's interval in ticks
//! when it is made, and the server's tick at every call; the server
//! asks it which cron to run (`next`), says when a run starts (`start`)
//! and how it ended (`finish`). Unit-tested here, and by a model-based
//! fuzzer (`cron_fuzz.zig`), without a server.
//!
//! The rules (`docs/internal/decision-cron.md` says why each):
//!
//! - Every cron is due when the schedule is made: at every start of the
//!   server. Nothing of it is persisted.
//! - One run at a time, for the whole server. Among the crons that are
//!   due, the one due longest runs first; ties go by table order (the
//!   operations' order). So crons take at most one pipeline slot, a
//!   burst at start is spread out, and the order is deterministic.
//! - The interval counts from the end of a run to the start of the next,
//!   not from start to start: a cron slower than its interval is not
//!   due for ever. Intervals missed while the cron could not start are
//!   never made up: a cron that waited runs once, when it can.
//! - How a run ended decides the wait before the next (`finish`):
//!   applied, the interval; failed, the interval doubled once per
//!   failure in a row after the first, up to the larger of the interval
//!   and `protocol.cron_backoff_max_ms`; refused for want of room (the
//!   server had no place for the workers it dispatched, or no log to
//!   record them in), the interval, and the failures in a row are left
//!   as they were.
//!
//! The contract is "at least the interval apart": it counts ticks, as
//! every other timeout of the server does, and a tick that lags under
//! load makes a run later, never earlier, which the contract allows.
//! Ticks wrap (`u32`); the schedule never compares two ticks, only the
//! ticks elapsed between two calls, which are far below half the range.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("constants.zig");

/// How a cron's run ended, as the server tells the schedule.
pub const Outcome = enum {
    /// Its transaction committed, or it had nothing to commit.
    applied,
    /// The handler threw, its answer broke the protocol or was refused
    /// as failed, a prefetch query or a write failed, or the sidecar
    /// did not answer in time or its connection closed during the run.
    failed,
    /// The server could not take it now: no places for the workers it
    /// dispatched, or no log to record them in (one turned off after a
    /// write to it failed, until the server is restarted). Not the
    /// cron's fault: no backoff, and the failures in a row are left.
    no_room,
};

pub const Schedule = struct {
    entries: [constants.crons_max]Entry,
    /// How many of `entries` are crons: the project's.
    count: u8,
    /// The cron whose run is in flight. One at a time.
    running: ?u8,
    /// The tick of the last call: what the next call's elapsed ticks
    /// are counted from.
    tick_last: u32,

    pub const State = enum { waiting, due, running };

    pub const Entry = struct {
        interval_ticks: u32,
        state: State,
        /// While `.waiting`: the ticks left before it is due. Zero
        /// otherwise.
        wait_ticks: u32,
        /// While `.due`: the ticks it has been due, saturating. What
        /// "due longest" compares. Zero otherwise.
        late_ticks: u32,
        /// Runs in a row that failed. Back to zero when one is applied.
        failures: u32,
        /// While `.running`: the tick its run started.
        started_tick: u32,
    };

    /// What the server logs of a run that ended.
    pub const Finished = struct {
        /// Ticks before the cron is due again.
        wait_ticks: u32,
        /// Runs in a row that failed, this one included.
        failures: u32,
        /// Ticks from the start of the run to its end.
        duration_ticks: u32,
    };

    /// A schedule for crons with these intervals, in table order. Every
    /// one is due at `tick`.
    pub fn init(intervals_ticks: []const u32, tick: u32) Schedule {
        assert(intervals_ticks.len <= constants.crons_max);
        var schedule: Schedule = .{
            .entries = undefined,
            .count = @intCast(intervals_ticks.len),
            .running = null,
            .tick_last = tick,
        };
        for (intervals_ticks, schedule.entries[0..intervals_ticks.len]) |interval, *entry| {
            assert(interval >= constants.cron_interval_min_ticks);
            assert(interval <= constants.cron_interval_max_ticks);
            entry.* = .{
                .interval_ticks = interval,
                .state = .due,
                .wait_ticks = 0,
                .late_ticks = 0,
                .failures = 0,
                .started_tick = 0,
            };
        }
        schedule.invariants();
        return schedule;
    }

    /// Count the ticks since the last call: crons whose wait is over
    /// become due. The server calls it every tick, so that a long time
    /// with nothing else asked of the schedule never adds up to half
    /// the range of the counter; `next`, `start` and `finish` call it
    /// first.
    pub fn advance(schedule: *Schedule, tick: u32) void {
        const elapsed = tick -% schedule.tick_last;
        // Ticks only move forward, and each call is at most a few
        // ticks after the last. Far below half the range: a tick before
        // the last would read as nearly all of it.
        assert(elapsed < 1 << 31);
        schedule.tick_last = tick;
        if (elapsed == 0) return;
        for (schedule.entries[0..schedule.count]) |*entry| {
            switch (entry.state) {
                .waiting => {
                    assert(entry.wait_ticks > 0);
                    if (elapsed < entry.wait_ticks) {
                        entry.wait_ticks -= elapsed;
                    } else {
                        entry.late_ticks = elapsed - entry.wait_ticks;
                        entry.wait_ticks = 0;
                        entry.state = .due;
                    }
                },
                .due => entry.late_ticks +|= elapsed,
                .running => {},
            }
        }
    }

    /// The cron to run now: of those due, the one due longest, the
    /// first in table order on a tie. Null while one is running, and
    /// when none is due.
    pub fn next(schedule: *Schedule, tick: u32) ?u8 {
        schedule.advance(tick);
        if (schedule.running != null) return null;
        var best: ?u8 = null;
        for (schedule.entries[0..schedule.count], 0..) |*entry, index| {
            if (entry.state != .due) continue;
            assert(entry.wait_ticks == 0);
            if (best) |best_index| {
                // Strictly longer: an equal one later in the table
                // does not take the place of an earlier one.
                if (entry.late_ticks <= schedule.entries[best_index].late_ticks) continue;
            }
            best = @intCast(index);
        }
        if (best) |index| assert(schedule.entries[index].state == .due);
        return best;
    }

    /// The run of cron `index` starts: the one `next` named.
    pub fn start(schedule: *Schedule, index: u8, tick: u32) void {
        assert(index < schedule.count);
        assert(schedule.running == null);
        // Pair: the server starts the cron it was told to, and no
        // other. The whole table is read again: paid for in tests.
        if (constants.verify) assert(schedule.next(tick) == index);
        schedule.advance(tick);
        const entry = &schedule.entries[index];
        assert(entry.state == .due);
        assert(entry.wait_ticks == 0);
        entry.state = .running;
        entry.late_ticks = 0;
        entry.started_tick = tick;
        schedule.running = index;
        if (constants.verify) schedule.invariants();
    }

    /// The run of cron `index`, the one running, ended with `outcome`.
    /// Its next run is due after the wait this returns, counted from
    /// now: from the end of this run.
    pub fn finish(schedule: *Schedule, index: u8, tick: u32, outcome: Outcome) Finished {
        assert(index < schedule.count);
        assert(schedule.running.? == index);
        schedule.advance(tick);
        const entry = &schedule.entries[index];
        assert(entry.state == .running);
        switch (outcome) {
            .applied => entry.failures = 0,
            .failed => entry.failures +|= 1,
            // Not counted either way: the cron did nothing wrong, and
            // it has not shown it would now succeed.
            .no_room => {},
        }
        const wait = switch (outcome) {
            .applied, .no_room => entry.interval_ticks,
            .failed => wait_ticks(entry.interval_ticks, entry.failures),
        };
        assert(wait >= entry.interval_ticks);
        entry.state = .waiting;
        entry.wait_ticks = wait;
        entry.late_ticks = 0;
        schedule.running = null;
        if (constants.verify) schedule.invariants();
        return .{
            .wait_ticks = wait,
            .failures = entry.failures,
            .duration_ticks = tick -% entry.started_tick,
        };
    }

    /// The wait after a run that failed, the `failures`-th in a row:
    /// the interval, doubled once per failure after the first, never
    /// more than the larger of the interval and the backoff's most.
    pub fn wait_ticks(interval_ticks: u32, failures: u32) u32 {
        assert(interval_ticks >= constants.cron_interval_min_ticks);
        assert(interval_ticks <= constants.cron_interval_max_ticks);
        assert(failures >= 1);
        const cap = @max(interval_ticks, constants.cron_backoff_max_ticks);
        var wait = interval_ticks;
        var doublings: u32 = failures - 1;
        // Bounded by the doublings from the least interval to the
        // largest cap: about 23 (`cron_interval_max_ticks` < 2^23 ×
        // `cron_interval_min_ticks`), and 32 bounds any.
        var steps: u32 = 0;
        while (doublings > 0 and wait < cap) : (doublings -= 1) {
            steps += 1;
            assert(steps <= 32);
            // No overflow: wait < cap <= cron_interval_max_ticks < 2^31.
            wait = @min(cap, wait * 2);
        }
        assert(wait >= interval_ticks);
        assert(wait <= cap);
        if (failures == 1) assert(wait == interval_ticks);
        return wait;
    }

    pub fn invariants(schedule: *const Schedule) void {
        assert(schedule.count <= constants.crons_max);
        var running_count: u32 = 0;
        for (schedule.entries[0..schedule.count], 0..) |*entry, index| {
            assert(entry.interval_ticks >= constants.cron_interval_min_ticks);
            assert(entry.interval_ticks <= constants.cron_interval_max_ticks);
            switch (entry.state) {
                .waiting => {
                    assert(entry.wait_ticks > 0);
                    assert(entry.wait_ticks <=
                        @max(entry.interval_ticks, constants.cron_backoff_max_ticks));
                    assert(entry.late_ticks == 0);
                },
                .due => assert(entry.wait_ticks == 0),
                .running => {
                    assert(entry.wait_ticks == 0);
                    assert(entry.late_ticks == 0);
                    assert(schedule.running.? == index);
                    running_count += 1;
                },
            }
        }
        assert(running_count <= 1);
        assert((running_count == 1) == (schedule.running != null));
    }
};

// =====================================================================
// Tests. Every rule of the module's doc comment, without a server.
// =====================================================================

const testing = std.testing;
const second_ticks: u32 = 1_000 / constants.tick_ms;
const minute_ticks: u32 = 60 * second_ticks;

test "cron: every cron is due at start, and runs in table order" {
    var schedule = Schedule.init(&.{ minute_ticks, second_ticks, 5 * second_ticks }, 7);
    for (0..3) |index| {
        const cron = schedule.next(7).?;
        try testing.expectEqual(@as(u8, @intCast(index)), cron);
        schedule.start(cron, 7);
        // One at a time: nothing else is offered while it runs.
        try testing.expectEqual(@as(?u8, null), schedule.next(7));
        _ = schedule.finish(cron, 7, .applied);
    }
    try testing.expectEqual(@as(?u8, null), schedule.next(7));
}

test "cron: the interval counts from the end of a run" {
    var schedule = Schedule.init(&.{second_ticks}, 0);
    schedule.start(schedule.next(0).?, 0);
    // A run longer than the interval: the cron is not due again at once.
    const finished = schedule.finish(0, 3 * second_ticks, .applied);
    try testing.expectEqual(second_ticks, finished.wait_ticks);
    try testing.expectEqual(3 * second_ticks, finished.duration_ticks);
    try testing.expectEqual(@as(?u8, null), schedule.next(4 * second_ticks - 1));
    try testing.expectEqual(@as(?u8, 0), schedule.next(4 * second_ticks));
}

test "cron: missed intervals are not made up" {
    var schedule = Schedule.init(&.{second_ticks}, 0);
    schedule.start(schedule.next(0).?, 0);
    _ = schedule.finish(0, 0, .applied);
    // Ten intervals pass with no chance to run: one run, then the
    // interval again.
    try testing.expectEqual(@as(?u8, 0), schedule.next(10 * second_ticks));
    schedule.start(0, 10 * second_ticks);
    _ = schedule.finish(0, 10 * second_ticks, .applied);
    try testing.expectEqual(@as(?u8, null), schedule.next(11 * second_ticks - 1));
    try testing.expectEqual(@as(?u8, 0), schedule.next(11 * second_ticks));
}

test "cron: the one due longest runs first; ties by table order" {
    var schedule = Schedule.init(&.{ 3 * second_ticks, second_ticks, second_ticks }, 0);
    // Run all three once at tick 0, in table order.
    for (0..3) |_| {
        const cron = schedule.next(0).?;
        schedule.start(cron, 0);
        _ = schedule.finish(cron, 0, .applied);
    }
    // At 3 s: cron 1 and 2 have been due 2 s, cron 0 for none. Cron 1
    // first (a tie with 2, earlier in the table).
    try testing.expectEqual(@as(?u8, 1), schedule.next(3 * second_ticks));
    schedule.start(1, 3 * second_ticks);
    _ = schedule.finish(1, 3 * second_ticks + 5, .applied);
    // Cron 2 has been due longest, then 0.
    try testing.expectEqual(@as(?u8, 2), schedule.next(3 * second_ticks + 5));
    schedule.start(2, 3 * second_ticks + 5);
    _ = schedule.finish(2, 3 * second_ticks + 6, .applied);
    try testing.expectEqual(@as(?u8, 0), schedule.next(3 * second_ticks + 6));
}

test "cron: backoff doubles to its cap and resets on success" {
    const interval = second_ticks;
    const cap = constants.cron_backoff_max_ticks;
    var schedule = Schedule.init(&.{interval}, 0);
    var tick: u32 = 0;
    var expected = interval;
    for (1..40) |failures| {
        const cron = schedule.next(tick).?;
        schedule.start(cron, tick);
        const finished = schedule.finish(cron, tick, .failed);
        try testing.expectEqual(@as(u32, @intCast(failures)), finished.failures);
        try testing.expectEqual(expected, finished.wait_ticks);
        expected = @min(cap, expected * 2);
        // Not before the wait, at the wait.
        try testing.expectEqual(@as(?u8, null), schedule.next(tick + finished.wait_ticks - 1));
        tick += finished.wait_ticks;
    }
    try testing.expectEqual(cap, expected);
    schedule.start(schedule.next(tick).?, tick);
    const applied = schedule.finish(0, tick, .applied);
    try testing.expectEqual(@as(u32, 0), applied.failures);
    try testing.expectEqual(interval, applied.wait_ticks);
    // And the next failure starts from the interval again.
    tick += interval;
    schedule.start(schedule.next(tick).?, tick);
    try testing.expectEqual(interval, schedule.finish(0, tick, .failed).wait_ticks);
}

test "cron: an interval over the backoff's cap is never backed off past" {
    const interval = 10 * minute_ticks;
    for ([_]u32{ 1, 2, 3, 30 }) |failures| {
        try testing.expectEqual(interval, Schedule.wait_ticks(interval, failures));
    }
    try testing.expectEqual(
        constants.cron_backoff_max_ticks,
        Schedule.wait_ticks(constants.cron_interval_min_ticks, std.math.maxInt(u32)),
    );
}

test "cron: a run refused for room leaves the failures alone" {
    var schedule = Schedule.init(&.{second_ticks}, 0);
    var tick: u32 = 0;
    for (0..2) |_| {
        schedule.start(schedule.next(tick).?, tick);
        tick += schedule.finish(0, tick, .failed).wait_ticks;
    }
    schedule.start(schedule.next(tick).?, tick);
    const refused = schedule.finish(0, tick, .no_room);
    try testing.expectEqual(@as(u32, 2), refused.failures);
    try testing.expectEqual(second_ticks, refused.wait_ticks);
    tick += refused.wait_ticks;
    // The next failure is the third in a row.
    schedule.start(schedule.next(tick).?, tick);
    const failed = schedule.finish(0, tick, .failed);
    try testing.expectEqual(@as(u32, 3), failed.failures);
    try testing.expectEqual(4 * second_ticks, failed.wait_ticks);
}

test "cron: the tick counter wraps" {
    const start_tick: u32 = std.math.maxInt(u32) - 50;
    var schedule = Schedule.init(&.{ second_ticks, second_ticks }, start_tick);
    schedule.start(schedule.next(start_tick).?, start_tick);
    _ = schedule.finish(0, start_tick +% 10, .applied);
    // Cron 1 has waited since the start; cron 0 waits its interval,
    // across the wrap.
    try testing.expectEqual(@as(?u8, 1), schedule.next(start_tick +% 10));
    schedule.start(1, start_tick +% 10);
    const finished = schedule.finish(1, start_tick +% 30, .applied);
    try testing.expectEqual(@as(u32, 20), finished.duration_ticks);
    const due_tick = start_tick +% 10 +% second_ticks;
    try testing.expect(due_tick < start_tick); // Past the wrap.
    try testing.expectEqual(@as(?u8, null), schedule.next(due_tick -% 1));
    try testing.expectEqual(@as(?u8, 0), schedule.next(due_tick));
}

test "cron: lateness saturates and ties fall to table order" {
    var schedule = Schedule.init(&.{ second_ticks, second_ticks }, 0);
    schedule.entries[0].late_ticks = std.math.maxInt(u32) - 1;
    schedule.entries[1].late_ticks = std.math.maxInt(u32);
    schedule.advance(5);
    try testing.expectEqual(std.math.maxInt(u32), schedule.entries[0].late_ticks);
    try testing.expectEqual(@as(?u8, 0), schedule.next(5));
}

test "cron: no crons" {
    var schedule = Schedule.init(&.{}, 0);
    try testing.expectEqual(@as(?u8, null), schedule.next(1_000));
    schedule.invariants();
}
