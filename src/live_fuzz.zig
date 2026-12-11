//! Live streams fuzzer: the streams' bookkeeping (`framework/live.zig`)
//! against a model of its rules (`docs/internal/decision-live-updates.md`), written
//! the plain way.
//!
//! The model keeps time as absolute ticks in 64 bits: when each stream
//! opened, may be rendered again, was first seen due, last finished a
//! send, and when each refusal was. The machine keeps countdowns and
//! counts moved on by ticks of 32 bits that wrap, and a run starts near
//! the wrap now and then. Where the machine asks the storage's commit
//! counters whether a stream is due, the model is told every commit and
//! keeps, per stream, the tables written since the counter it holds.
//!
//! Each step moves time on (not at all, a tick, up to past a lifetime),
//! then does one thing a server does: open a stream for one of a few
//! visitors (so the caps are hit), close one, end a visitor's streams,
//! commit to random tables, run a first render, ask which stream to
//! re-render and start it, end a render (a page, the same page, or a
//! failure), end a send, send a heartbeat, end a stream that has lived
//! its time, and turn on or off a connection waiting for a slot. After
//! every step the machine's state must be the model's. Checked besides:
//!
//! - Places: a request is refused exactly when the caps are full, and
//!   its retry is within what the refusals of the window allow. A
//!   request whose first render ended without a page is told the retry
//!   of one refusal more (`retry_now`), and no refusal is counted.
//! - `next`: one re-render in flight at most; the stream named may be
//!   re-rendered now (due, not sending, past its gap or backoff, and
//!   overdue while a connection waits); one is named whenever one may
//!   be; and round robin: while a stream may be re-rendered, no other
//!   is started twice before it.
//! - Heartbeats and expiry: named when due, never before.
//! - Quiet: with no more writes and renders that succeed, every stream
//!   ends up holding a counter past the last write to each table it
//!   read, within a bounded time.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("framework/constants.zig");
const live = @import("framework/live.zig");
const storage = @import("framework/storage.zig");
const FuzzArgs = @import("fuzz_lib.zig").FuzzArgs;
const PRNG = @import("stdx").PRNG;

const log = std.log.scoped(.fuzz);

const Streams = live.Streams;
const TableSet = storage.TableSet;
const streams_max = constants.live_streams_max;

/// The streams the machine could have, apart from it.
const Model = struct {
    streams: [streams_max]Stream,
    rerender: ?u8,
    /// Commits so far: what the machine's counter must be.
    counter: u64,
    /// The newest refusals' ticks, a ring. Only counts up to the most
    /// that changes the retry matter, and one more.
    refusals: [refusal_ring_size]u64,
    refusals_count: u64,

    const refusal_ring_size = constants.live_retry_max_ms / constants.live_retry_per_refusal_ms + 1;

    const Stream = struct {
        state: Streams.State,
        visitor: u128,
        opened_at: u64,
        /// The tick its lifetime ends, as the machine set it at open.
        life_end: u64,
        rendered: bool,
        rendering: bool,
        sending: bool,
        reads: TableSet,
        /// The commits the stream holds, and those at its render's
        /// dispatch while one is in flight.
        counter_held: u64,
        counter_dispatch: u64,
        /// Tables written since the counter it holds; since dispatch.
        dirty: TableSet,
        dirty_dispatch: TableSet,
        checksum: u128,
        failures: u32,
        /// The tick from which it may be rendered again.
        render_after: u64,
        /// The tick `next` first saw it due.
        due_since: ?u64,
        last_send_end: u64,
        /// Streams started while this one could have been, since it last
        /// could not be or was started: one started twice is unfair.
        passed: u64,
    };

    const stream_free: Stream = .{
        .state = .free,
        .visitor = 0,
        .opened_at = 0,
        .life_end = 0,
        .rendered = false,
        .rendering = false,
        .sending = false,
        .reads = 0,
        .counter_held = 0,
        .counter_dispatch = 0,
        .dirty = 0,
        .dirty_dispatch = 0,
        .checksum = 0,
        .failures = 0,
        .render_after = 0,
        .due_since = null,
        .last_send_end = 0,
        .passed = 0,
    };

    fn due(stream: *const Stream) bool {
        return stream.rendered and stream.dirty & stream.reads != 0;
    }

    fn eligible(stream: *const Stream, now: u64, waiting: bool) bool {
        if (stream.state != .open) return false;
        if (!due(stream)) return false;
        if (stream.rendering or stream.sending) return false;
        if (now < stream.render_after) return false;
        if (waiting) return now - stream.due_since.? > constants.live_overdue_ticks;
        return true;
    }

    /// The wait after the `failures`-th failure in a row: no loop.
    fn backoff(failures: u32) u64 {
        assert(failures >= 1);
        const min: u64 = constants.live_backoff_min_ticks;
        const max: u64 = constants.live_backoff_max_ticks;
        if (failures > 10) return max;
        return @min(max, min * std.math.pow(u64, 2, failures - 1));
    }

    /// The retry's bounds for the refusals in the window, as the model
    /// counts them: those surely counted, at most 5 s old, and those
    /// that may be, under 5.5 s old (one bucket more); and `uncounted`
    /// more, now: the request told to ask again after its first page
    /// was not given (`Streams.retry_now`) is reckoned as one.
    fn retry_bounds(model: *const Model, now: u64, uncounted: u32) struct { min: u32, max: u32 } {
        assert(uncounted <= 1);
        const window = constants.live_refusal_window_ms / constants.tick_ms;
        const bucket = constants.live_refusal_bucket_ticks;
        var surely: u32 = uncounted;
        var maybe: u32 = uncounted;
        const held = @min(model.refusals_count, refusal_ring_size);
        for (model.refusals[0..held]) |at| {
            if (now - at <= window) surely += 1;
            if (now - at < window + bucket) maybe += 1;
        }
        return .{ .min = retry_base(surely) * 4 / 5, .max = retry_base(maybe) * 6 / 5 };
    }

    fn retry_base(refusals: u32) u32 {
        const wanted = @as(u64, refusals) * constants.live_retry_per_refusal_ms;
        const bounded = @min(constants.live_retry_max_ms, wanted);
        return @intCast(@max(constants.live_retry_min_ms, bounded));
    }
};

const Stats = struct {
    steps: u64 = 0,
    opens: u64 = 0,
    refused_visitor: u64 = 0,
    refused_all: u64 = 0,
    floods: u64 = 0,
    closed_rendering: u64 = 0,
    first_failed: u64 = 0,
    first_retries: u64 = 0,
    sent: u64 = 0,
    unchanged: u64 = 0,
    failed: u64 = 0,
    backoff_capped: u64 = 0,
    rerenders: u64 = 0,
    rerenders_overdue: u64 = 0,
    fairness_checks: u64 = 0,
    heartbeats: u64 = 0,
    expired: u64 = 0,
    sessions: u64 = 0,
    quiet: u64 = 0,
};

/// What a run is for, beside everything else it does.
const Mode = enum {
    /// Few visitors: one's cap is hit.
    visitors_few,
    /// Many visitors: every place is taken.
    visitors_many,
    /// Every re-render fails, for one visitor's streams, closed only by
    /// their lifetime: the backoff reaches its most only after six
    /// failures in a row, and the streams due take turns.
    failing,
};

const Action = enum {
    open,
    close,
    session,
    commit,
    render_first,
    rerender,
    render_end,
    send_end,
    heartbeat,
    expire,
    waiting,
    flood,
};

pub fn main(allocator: std.mem.Allocator, args: FuzzArgs) !void {
    _ = allocator;
    const events_max = args.events_max orelse 100_000;
    var prng = PRNG.from_seed(args.seed);
    var stats: Stats = .{};

    var run_index: u32 = 0;
    while (stats.steps < events_max) : (run_index += 1) {
        // The modes in turn, so that a smoke run of three or four runs
        // has each.
        const mode: Mode = @enumFromInt(run_index % @typeInfo(Mode).@"enum".fields.len);
        var harness: Harness = undefined;
        harness.init(&prng, &stats, mode);
        // Short runs: many sets of weights, each from an empty table.
        harness.run(@min(events_max - stats.steps, prng.range_inclusive(u64, 2_000, 3_000)));
    }
    log.info("live fuzz: steps={d} opens={d} refused_visitor={d} refused_all={d} " ++
        "sent={d} unchanged={d} failed={d} capped={d} rerenders={d} overdue={d} " ++
        "fairness={d} closed_rendering={d} first_failed={d} first_retries={d} heartbeats={d} " ++
        "expired={d} sessions={d} quiet={d} floods={d}", .{
        stats.steps,             stats.opens,           stats.refused_visitor,
        stats.refused_all,       stats.sent,            stats.unchanged,
        stats.failed,            stats.backoff_capped,  stats.rerenders,
        stats.rerenders_overdue, stats.fairness_checks, stats.closed_rendering,
        stats.first_failed,      stats.first_retries,   stats.heartbeats,
        stats.expired,           stats.sessions,        stats.quiet,
        stats.floods,
    });
    if (events_max >= 10_000) {
        // The steps reached what they are for.
        assert(stats.refused_visitor > 0);
        assert(stats.refused_all > 0);
        assert(stats.floods > 0);
        assert(stats.sent > 0);
        assert(stats.unchanged > 0);
        assert(stats.failed > 0);
        assert(stats.backoff_capped > 0);
        assert(stats.rerenders_overdue > 0);
        assert(stats.fairness_checks > 0);
        assert(stats.closed_rendering > 0);
        assert(stats.first_failed > 0);
        assert(stats.first_retries > 0);
        assert(stats.heartbeats > 0);
        assert(stats.expired > 0);
        assert(stats.sessions > 0);
        assert(stats.quiet > 0);
    }
}

const Harness = struct {
    prng: *PRNG,
    stats: *Stats,
    streams: Streams,
    model: Model,
    commits: storage.Commits,
    now: u64,
    waiting: bool,
    visitors_count: u32,
    mode: Mode,
    weights: std.enums.EnumFieldStruct(Action, u64, null),

    fn init(harness: *Harness, prng: *PRNG, stats: *Stats, mode: Mode) void {
        // The first tick is near the wrap, now and then: the machine's
        // ticks wrap there, and the model's do not.
        const tick_first: u32 = if (prng.boolean())
            std.math.maxInt(u32) - prng.int_inclusive(u32, 100_000)
        else
            prng.int(u32);
        harness.* = .{
            .prng = prng,
            .stats = stats,
            .streams = undefined,
            .model = .{
                .streams = .{Model.stream_free} ** streams_max,
                .rerender = null,
                .counter = 0,
                .refusals = undefined,
                .refusals_count = 0,
            },
            .commits = .{},
            .now = tick_first,
            .waiting = false,
            .visitors_count = switch (mode) {
                .visitors_few => prng.range_inclusive(u32, 1, 8),
                .visitors_many => prng.range_inclusive(u32, 17, 100),
                .failing => 1,
            },
            .mode = mode,
            .weights = .{
                .open = prng.range_inclusive(u64, 5, 30),
                .close = prng.range_inclusive(u64, 0, 5),
                .session = prng.range_inclusive(u64, 1, 3),
                .commit = prng.range_inclusive(u64, 1, 20),
                .render_first = prng.range_inclusive(u64, 1, 20),
                .rerender = prng.range_inclusive(u64, 1, 30),
                .render_end = prng.range_inclusive(u64, 1, 30),
                .send_end = prng.range_inclusive(u64, 1, 30),
                .heartbeat = prng.range_inclusive(u64, 1, 5),
                .expire = prng.range_inclusive(u64, 1, 5),
                .waiting = prng.range_inclusive(u64, 1, 5),
                .flood = 1,
            },
        };
        harness.streams.init(tick_first);
        harness.agree();
    }

    fn tick(harness: *const Harness) u32 {
        return @truncate(harness.now);
    }

    fn run(harness: *Harness, steps: u64) void {
        // Of re-renders: all in a failing run.
        const failure_ratio = if (harness.mode == .failing)
            PRNG.ratio(1, 1)
        else
            PRNG.ratio(harness.prng.int_inclusive(u64, 8), 10);
        switch (harness.mode) {
            .visitors_few => {},
            // Places are taken faster than they are freed.
            .visitors_many => {
                harness.weights.open += 20;
                harness.weights.close = 0;
            },
            // Each due stream fails again as soon as it may.
            .failing => {
                harness.weights.close = 0;
                harness.weights.session = 0;
                harness.weights.rerender += 20;
                harness.weights.render_end += 20;
            },
        }
        for (0..steps) |_| {
            harness.stats.steps += 1;
            harness.now += harness.elapsed();
            harness.streams.advance(harness.tick());
            harness.agree();
            switch (harness.prng.enum_weighted(Action, harness.weights)) {
                .open => harness.step_open(),
                .close => harness.step_close(),
                .session => harness.step_session(),
                .commit => harness.step_commit(),
                .render_first => harness.step_render_first(),
                .rerender => harness.step_next(true),
                .render_end => harness.step_render_end(failure_ratio),
                .send_end => harness.step_send_end(),
                .heartbeat => harness.step_heartbeat(),
                .expire => harness.step_expire(),
                .waiting => harness.waiting = !harness.waiting,
                .flood => harness.step_flood(),
            }
            // The server asks every tick: the stream named is not
            // always started.
            harness.step_next(false);
            harness.agree();
            if (harness.prng.chance(PRNG.ratio(1, 2_000))) harness.quiet();
        }
        harness.quiet();
    }

    fn elapsed(harness: *Harness) u64 {
        const prng = harness.prng;
        return switch (prng.int_inclusive(u8, 9)) {
            0, 1 => 0,
            2, 3 => 1,
            4, 5 => prng.range_inclusive(u64, 1, 60),
            6 => prng.range_inclusive(u64, 1, 600),
            7 => prng.range_inclusive(u64, 1, 4_000),
            8 => if (prng.chance(PRNG.ratio(1, 20)))
                prng.range_inclusive(u64, 1, 2 * constants.live_lifetime_ticks)
            else
                prng.range_inclusive(u64, 1, 100),
            9 => constants.live_overdue_ticks + prng.int_inclusive(u64, 2),
            else => unreachable,
        };
    }

    /// A random place in the given state, by the model.
    fn pick(harness: *Harness, comptime predicate: fn (*const Model.Stream) bool) ?u8 {
        var chosen: ?u8 = null;
        var seen: u64 = 0;
        for (&harness.model.streams, 0..) |*stream, index| {
            if (!predicate(stream)) continue;
            seen += 1;
            // Reservoir sampling: each is chosen with chance 1/seen.
            if (harness.prng.int_inclusive(u64, seen - 1) == 0) chosen = @intCast(index);
        }
        return chosen;
    }

    fn step_open(harness: *Harness) void {
        harness.open(harness.prng.range_inclusive(u32, 1, harness.visitors_count));
    }

    /// Many requests in a few hundred ticks: refusals enough that their
    /// count in the window moves the retry off its least, and now and
    /// then to its most.
    fn step_flood(harness: *Harness) void {
        const requests = harness.prng.range_inclusive(u32, 50, 1_500);
        const spacing_max = harness.prng.range_inclusive(u64, 0, 4);
        for (0..requests) |_| {
            harness.now += harness.prng.int_inclusive(u64, spacing_max);
            harness.open(harness.prng.range_inclusive(u32, 1, harness.visitors_count));
        }
        harness.stats.floods += 1;
    }

    fn open(harness: *Harness, visitor: u128) void {
        const random: u64 = switch (harness.prng.int_inclusive(u8, 3)) {
            0 => 0,
            1 => std.math.maxInt(u64),
            else => harness.prng.int(u64),
        };
        var taken: u32 = 0;
        var taken_visitor: u32 = 0;
        var free: ?u8 = null;
        for (&harness.model.streams, 0..) |*stream, index| {
            if (stream.state == .free) {
                if (free == null) free = @intCast(index);
                continue;
            }
            taken += 1;
            if (stream.visitor == visitor) taken_visitor += 1;
        }
        const result = harness.streams.open(harness.tick(), visitor, random);
        harness.stats.opens += 1;
        if (taken == streams_max or taken_visitor == constants.live_streams_per_visitor_max) {
            if (taken == streams_max) harness.stats.refused_all += 1;
            if (taken < streams_max) harness.stats.refused_visitor += 1;
            const model = &harness.model;
            model.refusals[model.refusals_count % Model.refusal_ring_size] = harness.now;
            model.refusals_count += 1;
            const bounds = model.retry_bounds(harness.now, 0);
            assert(result.refused >= bounds.min);
            assert(result.refused <= bounds.max);
            return;
        }
        assert(taken_visitor < constants.live_streams_per_visitor_max);
        const index = result.stream;
        assert(index == free.?);
        const life = harness.streams.entries[index].life_ticks;
        assert(life >= constants.live_lifetime_ticks * 4 / 5);
        assert(life <= constants.live_lifetime_ticks * 6 / 5);
        harness.model.streams[index] = Model.stream_free;
        harness.model.streams[index].state = .open;
        harness.model.streams[index].visitor = visitor;
        harness.model.streams[index].opened_at = harness.now;
        harness.model.streams[index].life_end = harness.now + life;
    }

    fn is_open(stream: *const Model.Stream) bool {
        return stream.state == .open;
    }

    fn step_close(harness: *Harness) void {
        const index = harness.pick(is_open) orelse return;
        harness.close(index);
    }

    fn close(harness: *Harness, index: u8) void {
        const stream = &harness.model.streams[index];
        assert(stream.state == .open);
        harness.streams.close(index, harness.tick());
        if (stream.rendering) {
            harness.stats.closed_rendering += 1;
            stream.state = .ending;
        } else {
            harness.release(index);
        }
    }

    /// The place is free, or another stream's soon: it was passed by no
    /// one, and passed no one.
    fn release(harness: *Harness, index: u8) void {
        harness.model.streams[index] = Model.stream_free;
        for (&harness.model.streams) |*other| other.passed &= ~(@as(u64, 1) << @intCast(index));
    }

    fn step_session(harness: *Harness) void {
        const visitor: u128 = harness.prng.range_inclusive(u32, 1, harness.visitors_count);
        var expected: u64 = 0;
        for (&harness.model.streams, 0..) |*stream, index| {
            if (stream.state == .open and stream.visitor == visitor) {
                expected |= @as(u64, 1) << @intCast(index);
            }
        }
        var named: u64 = 0;
        var iterator = harness.streams.visitor_streams(visitor);
        while (iterator.next()) |index| {
            named |= @as(u64, 1) << @intCast(index);
            harness.close(index);
        }
        assert(named == expected);
        harness.stats.sessions += 1;
    }

    fn step_commit(harness: *Harness) void {
        const tables = harness.tables_random();
        if (tables == 0) return;
        harness.commits.commit(tables);
        harness.model.counter += 1;
        for (&harness.model.streams) |*stream| {
            if (stream.state == .free) continue;
            stream.dirty |= tables;
            if (stream.rendering) stream.dirty_dispatch |= tables;
        }
    }

    /// Of eight tables, and now and then the shared bit or every one.
    fn tables_random(harness: *Harness) TableSet {
        const prng = harness.prng;
        if (prng.chance(PRNG.ratio(1, 50))) return storage.tables_all;
        var tables: TableSet = prng.int(u8);
        if (prng.chance(PRNG.ratio(1, 3))) tables = @as(TableSet, 1) << prng.int_inclusive(u6, 7);
        if (prng.chance(PRNG.ratio(1, 20))) tables |= storage.table_overflow;
        return tables;
    }

    fn is_unrendered(stream: *const Model.Stream) bool {
        return stream.state == .open and !stream.rendered and !stream.rendering;
    }

    fn step_render_first(harness: *Harness) void {
        const index = harness.pick(is_unrendered) orelse return;
        harness.streams.render_start(index, harness.tick(), &harness.commits);
        harness.dispatched(index);
    }

    fn dispatched(harness: *Harness, index: u8) void {
        const stream = &harness.model.streams[index];
        stream.rendering = true;
        stream.counter_dispatch = harness.model.counter;
        stream.dirty_dispatch = 0;
    }

    /// Ask which stream to re-render, check the answer, and start it
    /// when `start`.
    fn step_next(harness: *Harness, start: bool) void {
        const model = &harness.model;
        // What `next` sees: the streams due from now.
        for (&model.streams) |*stream| {
            if (stream.state != .open) continue;
            if (Model.due(stream) and stream.due_since == null) stream.due_since = harness.now;
        }
        var eligible: u64 = 0;
        for (&model.streams, 0..) |*stream, index| {
            if (Model.eligible(stream, harness.now, harness.waiting)) {
                eligible |= @as(u64, 1) << @intCast(index);
            }
        }
        const named = harness.streams.next(harness.tick(), &harness.commits, harness.waiting);
        if (model.rerender != null) {
            assert(named == null);
            return;
        }
        // One is named whenever one may be, and only one that may be.
        assert((named == null) == (eligible == 0));
        const index = named orelse return;
        assert(eligible & (@as(u64, 1) << @intCast(index)) != 0);
        if (!start) return;
        harness.fairness(index, eligible);
        harness.streams.render_start(index, harness.tick(), &harness.commits);
        harness.dispatched(index);
        model.rerender = index;
        harness.stats.rerenders += 1;
        if (harness.waiting) harness.stats.rerenders_overdue += 1;
    }

    /// Round robin: a stream that could have been started at every start
    /// since it last could not is passed by no other stream twice.
    fn fairness(harness: *Harness, started: u8, eligible: u64) void {
        const bit = @as(u64, 1) << @intCast(started);
        for (&harness.model.streams, 0..) |*stream, index| {
            if (index == started or eligible & (@as(u64, 1) << @intCast(index)) == 0) {
                stream.passed = 0;
                continue;
            }
            assert(stream.passed & bit == 0);
            stream.passed |= bit;
            harness.stats.fairness_checks += 1;
        }
    }

    fn is_rendering(stream: *const Model.Stream) bool {
        return stream.state != .free and stream.rendering;
    }

    fn step_render_end(harness: *Harness, failure_ratio: PRNG.Ratio) void {
        const index = harness.pick(is_rendering) orelse return;
        // A first render fails now and then, whatever the run's ratio:
        // a stream whose first render failed is gone.
        const failure = if (harness.model.streams[index].rendered)
            failure_ratio
        else
            PRNG.ratio(1, 10);
        const rendered: Streams.Rendered = if (harness.prng.chance(failure))
            .failed
        else
            .{ .page = .{
                .reads = harness.tables_random() & harness.tables_random(),
                .checksum = harness.prng.int_inclusive(u128, 2),
            } };
        harness.render_end(index, rendered);
    }

    fn render_end(harness: *Harness, index: u8, rendered: Streams.Rendered) void {
        const model = &harness.model;
        const stream = &model.streams[index];
        const rerender = stream.rendered;
        if (rerender) {
            assert(model.rerender.? == index);
            model.rerender = null;
        }
        const ended = harness.streams.render_end(index, harness.tick(), rendered);
        stream.rendering = false;
        if (stream.state == .ending or (!rerender and rendered == .failed)) {
            if (stream.state == .open) harness.stats.first_failed += 1;
            assert(ended == .closed);
            harness.release(index);
            // Its request is told to ask again, as a refusal now would
            // be, and is not counted as one.
            if (!rerender) harness.retry_now();
            return;
        }
        switch (rendered) {
            .failed => {
                assert(ended == .failed);
                harness.stats.failed += 1;
                stream.failures += 1;
                const wait = Model.backoff(stream.failures);
                if (wait == constants.live_backoff_max_ticks) harness.stats.backoff_capped += 1;
                stream.render_after = harness.now + wait;
            },
            .page => |page| {
                const unchanged = rerender and page.checksum == stream.checksum;
                assert(ended == if (unchanged) Streams.RenderEnd.unchanged else .send);
                if (unchanged) harness.stats.unchanged += 1 else harness.stats.sent += 1;
                stream.rendered = true;
                stream.sending = !unchanged;
                stream.reads = page.reads;
                stream.checksum = page.checksum;
                stream.counter_held = stream.counter_dispatch;
                stream.dirty = stream.dirty_dispatch;
                stream.failures = 0;
                stream.due_since = null;
                stream.render_after = harness.now + constants.live_render_gap_ticks;
            },
        }
    }

    /// The retry told a request whose first page was not given: within
    /// the bounds of the refusals of the window and one more, and the
    /// machine's count of refusals as it was.
    fn retry_now(harness: *Harness) void {
        const random: u64 = switch (harness.prng.int_inclusive(u8, 3)) {
            0 => 0,
            1 => std.math.maxInt(u64),
            else => harness.prng.int(u64),
        };
        harness.streams.advance(harness.tick());
        const refusals = harness.streams.refusals;
        const retry = harness.streams.retry_now(harness.tick(), random);
        assert(std.meta.eql(harness.streams.refusals, refusals));
        const bounds = harness.model.retry_bounds(harness.now, 1);
        assert(retry >= bounds.min);
        assert(retry <= bounds.max);
        harness.stats.first_retries += 1;
    }

    fn is_sending(stream: *const Model.Stream) bool {
        return stream.state == .open and stream.sending;
    }

    fn step_send_end(harness: *Harness) void {
        const index = harness.pick(is_sending) orelse return;
        harness.streams.send_end(index, harness.tick());
        harness.model.streams[index].sending = false;
        harness.model.streams[index].last_send_end = harness.now;
    }

    fn step_heartbeat(harness: *Harness) void {
        var expected: ?u8 = null;
        for (&harness.model.streams, 0..) |*stream, index| {
            if (stream.state != .open or !stream.rendered) continue;
            if (stream.sending or stream.rendering) continue;
            if (harness.now - stream.last_send_end < constants.live_heartbeat_ticks) continue;
            expected = @intCast(index);
            break;
        }
        const named = harness.streams.heartbeat_next(harness.tick());
        assert(named == expected);
        const index = named orelse return;
        harness.streams.heartbeat_start(index, harness.tick());
        harness.model.streams[index].sending = true;
        harness.stats.heartbeats += 1;
    }

    fn step_expire(harness: *Harness) void {
        var expected: ?u8 = null;
        for (&harness.model.streams, 0..) |*stream, index| {
            if (stream.state != .open) continue;
            if (harness.now < stream.life_end) continue;
            assert(harness.now - stream.opened_at >= constants.live_lifetime_ticks * 4 / 5);
            expected = @intCast(index);
            break;
        }
        // Past the longest lifetime, every stream has been named.
        for (&harness.model.streams) |*stream| {
            if (stream.state != .open) continue;
            if (harness.now - stream.opened_at >= constants.live_lifetime_ticks * 6 / 5) {
                assert(expected != null);
            }
        }
        const named = harness.streams.expired_next(harness.tick());
        assert(named == expected);
        const index = named orelse return;
        harness.close(index);
        harness.stats.expired += 1;
    }

    /// No more writes, no connection waiting, every render ends with a
    /// page and every send ends: within a bounded time no stream is due,
    /// and each holds a counter past the last write to every table it
    /// read.
    fn quiet(harness: *Harness) void {
        harness.waiting = false;
        harness.stats.quiet += 1;
        // Every stream once, each after at most the longest backoff.
        const iterations_max = 4 * @as(u32, streams_max) + 2 * constants.live_backoff_max_ticks;
        for (0..iterations_max) |_| {
            harness.now += 1;
            for (0..streams_max) |index_usize| {
                const index: u8 = @intCast(index_usize);
                const stream = &harness.model.streams[index];
                if (stream.state == .free) continue;
                if (stream.rendering) harness.render_end(index, .{ .page = .{
                    .reads = harness.tables_random(),
                    .checksum = harness.prng.int_inclusive(u128, 2),
                } });
                if (is_sending(stream)) {
                    harness.streams.send_end(index, harness.tick());
                    stream.sending = false;
                    stream.last_send_end = harness.now;
                }
                if (is_unrendered(stream)) {
                    harness.streams.render_start(index, harness.tick(), &harness.commits);
                    harness.dispatched(index);
                }
            }
            harness.step_next(true);
            harness.agree();
            if (harness.quiet_done()) break;
        } else unreachable;
        for (&harness.streams.entries) |*entry| {
            if (entry.state != .open) continue;
            var rest = entry.reads;
            while (rest != 0) : (rest &= rest - 1) {
                assert(harness.commits.written_at[@ctz(rest)] <= entry.counter);
            }
        }
    }

    fn quiet_done(harness: *const Harness) bool {
        for (&harness.model.streams) |*stream| {
            if (stream.state == .free) continue;
            if (stream.rendering or stream.sending) return false;
            if (!stream.rendered) return false;
            if (Model.due(stream)) return false;
        }
        return true;
    }

    /// Each stream's state in the machine is the model's, now.
    fn agree(harness: *const Harness) void {
        const streams = &harness.streams;
        const model = &harness.model;
        const now = harness.now;
        streams.invariants();
        assert(streams.rerender == model.rerender);
        for (&streams.entries, &model.streams) |*entry, *stream| {
            assert(entry.state == stream.state);
            if (stream.state == .free) continue;
            assert(entry.visitor == stream.visitor);
            assert(entry.rendering == stream.rendering);
            if (stream.state == .ending) continue;
            assert(entry.rendered == stream.rendered);
            assert(entry.sending == stream.sending);
            assert(entry.failures == stream.failures);
            assert(entry.counter == stream.counter_held);
            if (stream.rendering) assert(entry.counter_dispatched == stream.counter_dispatch);
            assert(entry.wait_ticks == stream.render_after -| now);
            assert(entry.life_ticks == stream.life_end -| now);
            if (stream.rendered) {
                assert(entry.reads == stream.reads);
                assert(entry.checksum == stream.checksum);
            }
            assert(entry.due == (stream.due_since != null));
            if (stream.due_since) |since| {
                assert(Model.due(stream));
                assert(entry.due_ticks == @min(now - since, std.math.maxInt(u32)));
            }
            if (stream.rendered and !stream.sending) {
                assert(entry.quiet_ticks == @min(now - stream.last_send_end, std.math.maxInt(u32)));
            }
        }
    }
};
